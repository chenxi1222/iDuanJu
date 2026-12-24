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

    /// 播放头：Referer + identity（py 同款，避免 FLV 被压缩/限速）。
    private static func mediaHeaders() -> [String: String] {
        [
            "User-Agent": userAgent,
            "Referer": "https://www.douyu.com/",
            "Accept-Encoding": "identity",
        ]
    }

    private struct Tier {
        let rate: String
        let name: String
        let bit: Int64
    }

    /// 取流优化（对照 py 与 2026-12-24 实测）：
    /// - 只签名+请求一次：旧版先以 fa=0/iar=1 请求菜单（返回的流
    ///   被降到 900K），再对 cdnsWithName 每条线路并发重新签名取流；
    ///   实测 cdn 参数被服务端忽略、selected_cdn 恒为权重最高线路，
    ///   多线候选其实是同线重复，白白多发请求还易触发风控。
    /// - 改为 plain 参数 rate=0 一次请求同时拿菜单与播放地址。
    ///   画质封顶超清 2M（与虎牙一致）：蓝光 4M 实测实际均值达
    ///   4.43Mbps、2 秒窗口峰值近 7Mbps，手机网络稍有抖动就微卡；
    ///   原画常 6~20M。没有 2M 以内档时用最低档，绝不回落原画
    ///   （实测有房间只有原画 8.4M + 高清 900K，旧逻辑选了原画）。
    ///   返回档与目标档一致时直接用该地址，不一致才补一次请求。
    /// - py 的 _prepare_route 先验证 FLV 真有数据才接受：这里顺序
    ///   测速探流（地址可复用，探后同一地址播放），实测吞吐撑不住
    ///   该档码率就自动降一档再探；连续重解析（Failover/手动重试）
    ///   从下一档开始轮换，降画质换流畅，而不是换一条并不存在的线路。
    static func playStream(roomId: String) async throws -> LivePlayStream {
        let rid = roomId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rid.isEmpty else { throw LivePlatformError("斗鱼房间号无效") }
        let did = deviceId()
        let headers = roomHeaders(roomId: rid, did: did)
        let playURL = "https://www.douyu.com/lapi/live/getH5Play/\(LiveHTTP.enc(rid))"

        let first = try await fetchPlayData(
            roomId: rid, did: did, headers: headers, playURL: playURL, rate: "0")
        let tiers = liveArray(first["multirates"])
            .map {
                Tier(rate: liveStr($0["rate"]),
                     name: liveStr($0["name"]),
                     bit: liveInt($0["bit"]))
            }
            .filter { !$0.rate.isEmpty && $0.bit > 0 }
            .sorted { $0.bit > $1.bit }

        // 线路名只用于显示：取服务端实际选中的线路。
        var lineName = liveStr(first["selected_cdn"])
        for item in liveArray(first["cdnsWithName"])
        where liveStr(item["cdn"]) == lineName {
            let name = liveStr(item["name"])
            if !name.isEmpty { lineName = name }
        }

        // 目标档：不超 2M 的最高档；全超 2M 时用最低档（单档
        // 原画房间只能用它）；菜单为空时直接用首次返回的流。
        let desired = tiers.first(where: { $0.bit <= 2000 }) ?? tiers.last
        guard let desired else {
            return try stream(from: first, qualityName: "最高画质", lineName: lineName)
        }

        // 候选档顺序：目标档 -> 更低档（降序）；连续重解析轮换起点。
        var ordered: [Tier] = [desired]
        ordered.append(contentsOf: tiers.filter { $0.bit < desired.bit })
        let start = nextCandidateIndex(roomId: rid, count: ordered.count)
        let rotated = Array(ordered[start...]) + Array(ordered[..<start])

        var firstFetched: LivePlayStream?
        var lastError: Error?
        for tier in rotated {
            do {
                let stream: LivePlayStream
                if tier.rate == liveStr(first["rate"]) {
                    stream = try self.stream(
                        from: first,
                        qualityName: tier.name.isEmpty ? "最高画质" : tier.name,
                        lineName: lineName)
                } else {
                    let data = try await fetchPlayData(
                        roomId: rid, did: did, headers: headers,
                        playURL: playURL, rate: tier.rate)
                    stream = try self.stream(
                        from: data,
                        qualityName: tier.name.isEmpty ? "最高画质" : tier.name,
                        lineName: lineName)
                }
                if firstFetched == nil { firstFetched = stream }
                // 测速探流：吞吐撑得住该档码率（留 15% 余量）才用；
                // 撑不住降一档。已是候选最后一档时探通即用。
                if let mbps = await probeFLV(stream.url),
                   mbps >= Double(tier.bit) / 1000 * 0.85
                    || tier.rate == rotated.last?.rate {
                    return stream
                }
            } catch {
                lastError = error
            }
        }
        // 全部探不通时仍交回首个地址，让播放器 Failover 再轮换，
        // 好过直接报错（探速也可能被瞬时网络抖动误判）。
        if let firstFetched { return firstFetched }
        if let lastError { throw lastError }
        throw LivePlatformError("斗鱼取流失败，房间可能未开播")
    }

    /// 签名后 plain 参数取流（不带 ver/iar/ive/hevc/fa：
    /// 实测 fa=0+iar=1 会把流降到 900K，fa=1 的流推送明显更慢）。
    private static func fetchPlayData(
        roomId: String, did: String, headers: [String: String],
        playURL: String, rate: String
    ) async throws -> [String: Any] {
        let signed = try await sign(roomId: roomId, did: did)
        let json = try await LiveHTTP.postForm(
            url: playURL,
            headers: headers,
            form: "\(signed)&cdn=&rate=\(rate)"
        )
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

    /// 顺序测速探 FLV（py _prepare_route 的等价验证 + 吞吐测量）：
    /// 读满 384KB 或首字节后 2.5 秒截止，返回实测 Mbps（不含
    /// 首字节等待，实测 TTFB 可达 1.6 秒）；头不是 FLV、非 200
    /// 或 5 秒内连 96KB 都没收到判失败返回 nil。地址可复用，
    /// 探通后同一地址交给播放器，不再重新签名。
    private static func probeFLV(_ url: URL) async -> Double? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        for (k, v) in mediaHeaders() { req.setValue(v, forHTTPHeaderField: k) }
        let delegate = DouyuFLVProbeDelegate(targetBytes: 384 * 1024)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return await withCheckedContinuation { continuation in
            delegate.continuation = continuation
            let task = session.dataTask(with: req)
            delegate.task = task
            task.resume()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                delegate.expire()
            }
        }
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

/// FLV 测速探活代理：累积到目标字节数或首字节后 2.5 秒截止，
/// 按实测吞吐（Mbps，不含首字节等待）回调；首 3 字节不是 "FLV"
/// 或 HTTP 非 200 判失败（nil）；回调只触发一次，之后取消任务。
private final class DouyuFLVProbeDelegate: NSObject, URLSessionDataDelegate {
    var continuation: CheckedContinuation<Double?, Never>?
    var task: URLSessionTask?
    private let targetBytes: Int
    private var received = 0
    private var head: [UInt8] = []
    private var firstByteAt: Date?
    private var finished = false
    private let lock = NSLock()

    init(targetBytes: Int) { self.targetBytes = targetBytes }

    /// 当前实测吞吐；数据太少（<96KB）视为探失败。
    private func measuredMbps() -> Double? {
        guard head == [0x46, 0x4C, 0x56], received >= 96 * 1024,
              let firstByteAt else { return nil }
        let elapsed = max(Date().timeIntervalSince(firstByteAt), 0.1)
        return Double(received) * 8 / elapsed / 1_000_000
    }

    private func finish(_ mbps: Double?) {
        lock.lock()
        let first = !finished
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let task = self.task
        lock.unlock()
        guard first else { return }
        task?.cancel()
        continuation?.resume(returning: mbps)
    }

    /// 总截止：有足够数据就按当前吞吐结算（慢线会被判降档），
    /// 否则探失败。
    func expire() {
        lock.lock()
        let mbps = measuredMbps()
        lock.unlock()
        finish(mbps)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if (response as? HTTPURLResponse)?.statusCode == 200 {
            completionHandler(.allow)
        } else {
            completionHandler(.cancel)
            finish(nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if firstByteAt == nil { firstByteAt = Date() }
        if head.count < 3 {
            head.append(contentsOf: data.prefix(3 - head.count))
            if head.count == 3, head != [0x46, 0x4C, 0x56] {
                lock.unlock()
                finish(nil)
                return
            }
        }
        received += data.count
        let elapsed = firstByteAt.map { Date().timeIntervalSince($0) } ?? 0
        let done = received >= targetBytes || elapsed >= 2.5
        let mbps = done ? measuredMbps() : nil
        lock.unlock()
        if done { finish(mbps) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let mbps = measuredMbps()
        lock.unlock()
        finish(mbps)
    }
}
