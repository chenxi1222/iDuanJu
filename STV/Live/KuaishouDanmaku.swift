import Foundation

/// 快手直播弹幕：移动端增量 feed 轮询（非 WebSocket）。
///
/// 移植自 PureLive `kuaishou_danmaku.dart`：桌面端 WS 握手被签名
/// 浏览器请求挡住，移动端 `wap/live/feed` 匿名暴露同样的评论、
/// cursor 与在线人数。按服务端 `pullCycleSeconds` 节奏单飞轮询
/// （上一请求结束才排下一次），cursor 增量拉取，失败指数退避重连，
/// 与斗鱼/虎牙一样无限重连直到取消。
enum KuaishouDanmaku {
    static func start(roomId: String,
                      onMessage: @escaping (LiveDanmakuMessage) -> Void,
                      onStatus: @escaping (String) -> Void) -> LiveDanmakuConnection {
        let trimmed = roomId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onStatus("快手房间号为空")
            return LiveDanmakuConnection(onCancel: {})
        }
        let client = KuaishouDanmakuClient(roomId: trimmed, onMessage: onMessage, onStatus: onStatus)
        client.start()
        return LiveDanmakuConnection(onCancel: { client.cancel() })
    }
}

private final class KuaishouDanmakuClient {
    private let roomId: String
    private let onMessage: (LiveDanmakuMessage) -> Void
    private let onStatus: (String) -> Void

    private let queue = DispatchQueue(label: "stv.live.kuaishou-danmaku")
    private let callbackQueue = DispatchQueue(label: "stv.live.kuaishou-danmaku.callbacks")

    // Everything below is only touched on `queue` (poll runs in a Task
    // that hops back onto `queue` before mutating state).
    private var cancelled = false
    private var generation = 0
    private var liveStreamId = ""
    private var cursor = ""
    private var failures = 0
    private var connected = false
    private var seenIds = Set<String>()
    private var seenOrder: [String] = []

    private static let feedHosts = [
        "https://livev.m.chenzhongtech.com/wap/live/feed",
        "https://m.gifshow.com/wap/live/feed",
    ]
    private static let userAgent =
        "Mozilla/5.0 (Linux; Android 16; Mobile) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/139.0 Mobile Safari/537.36"

    init(roomId: String,
         onMessage: @escaping (LiveDanmakuMessage) -> Void,
         onStatus: @escaping (String) -> Void) {
        self.roomId = roomId
        self.onMessage = onMessage
        self.onStatus = onStatus
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.cancelled else { return }
            self.generation += 1
            self.reportStatus("正在连接快手弹幕")
            self.poll(generation: self.generation)
        }
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelled = true
            self.generation += 1
        }
    }

    private func reportStatus(_ text: String) {
        callbackQueue.async { [onStatus] in onStatus(text) }
    }

    private func poll(generation gen: Int) {
        let roomId = self.roomId
        let knownId = liveStreamId
        let cursor = self.cursor
        Task { [weak self] in
            guard let self else { return }
            do {
                let streamId = knownId.isEmpty
                    ? try await KuaishouLive.resolveLiveStreamId(roomId: roomId)
                    : knownId
                let batch = try await Self.fetchFeed(liveStreamId: streamId, cursor: cursor)
                self.queue.async {
                    guard !self.cancelled, self.generation == gen else { return }
                    self.liveStreamId = streamId
                    if !batch.cursor.isEmpty { self.cursor = batch.cursor }
                    self.failures = 0
                    if !self.connected {
                        self.connected = true
                        self.reportStatus("快手弹幕已连接")
                    }
                    for message in batch.messages where self.markSeen(message.id) {
                        self.callbackQueue.async { [onMessage = self.onMessage] in onMessage(message.value) }
                    }
                    self.scheduleNext(generation: gen, delay: batch.pullDelay)
                }
            } catch {
                self.queue.async {
                    guard !self.cancelled, self.generation == gen else { return }
                    self.connected = false
                    self.failures += 1
                    if self.failures == 1 {
                        self.reportStatus("快手弹幕断开，正在重连")
                    }
                    // 1s -> 2s -> 4s -> 8s 封顶，与 PureLive 一致但不放弃。
                    let delay = TimeInterval(1 << min(self.failures - 1, 3))
                    self.scheduleNext(generation: gen, delay: delay)
                }
            }
        }
    }

    private func scheduleNext(generation gen: Int, delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + max(delay, 1)) { [weak self] in
            guard let self, !self.cancelled, self.generation == gen else { return }
            self.poll(generation: gen)
        }
    }

    /// cursor 增量理论上不重复，但重连后服务端可能重发一批，按 id 去重。
    private func markSeen(_ id: String) -> Bool {
        guard seenIds.insert(id).inserted else { return false }
        seenOrder.append(id)
        if seenOrder.count > 2000 {
            for old in seenOrder.prefix(1000) { seenIds.remove(old) }
            seenOrder.removeFirst(1000)
        }
        return true
    }

    // MARK: - Feed

    private struct Batch {
        let cursor: String
        let pullDelay: TimeInterval
        let messages: [(id: String, value: LiveDanmakuMessage)]
    }

    private static func fetchFeed(liveStreamId: String, cursor: String) async throws -> Batch {
        var lastError: Error?
        for host in feedHosts {
            do {
                var url = "\(host)?liveStreamId=\(LiveHTTP.enc(liveStreamId))"
                if !cursor.isEmpty { url += "&cursor=\(LiveHTTP.enc(cursor))" }
                let (data, http) = try await LiveHTTP.data(url: url, headers: [
                    "User-Agent": userAgent,
                    "Accept": "application/json, text/plain, */*",
                    "Referer": "https://livev.m.chenzhongtech.com/",
                ])
                if let http, !(200..<300).contains(http.statusCode) {
                    throw LivePlatformError("快手弹幕接口 HTTP \(http.statusCode)")
                }
                return try parseFeed(data)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? LivePlatformError("快手弹幕拉取失败")
    }

    /// feed 返回双重编码：外层是 JSON 字符串，内层才是对象
    /// （2026-12-23 实测），也兼容直接对象与 `{data:{...}}` 包裹。
    private static func parseFeed(_ data: Data) throws -> Batch {
        var payload: Any? = try? JSONSerialization.jsonObject(
            with: data, options: [.fragmentsAllowed])
        var depth = 0
        while let text = payload as? String, depth < 3 {
            payload = try? JSONSerialization.jsonObject(
                with: Data(text.utf8), options: [.fragmentsAllowed])
            depth += 1
        }
        var dict = liveDict(payload)
        if let inner = dict["data"] as? [String: Any] { dict = inner }
        guard liveInt(dict["result"]) == 1 else {
            throw LivePlatformError("快手弹幕被拒绝（result \(liveStr(dict["result"]))）")
        }
        var messages: [(id: String, value: LiveDanmakuMessage)] = []
        for feed in liveArray(dict["liveStreamFeeds"]) {
            guard liveStr(feed["type"]).lowercased() == "comment" else { continue }
            let content = liveStr(feed["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { continue }
            let author = liveDict(feed["author"])
            let user = liveStr(author["userName"])
            let rawId = liveStr(feed["id"])
            let id = rawId.isEmpty
                ? "\(liveStr(feed["time"]))|\(liveStr(author["userId"]))|\(content)"
                : rawId
            messages.append((id, LiveDanmakuMessage(
                text: content,
                colorHex: "#FFFFFF",
                user: user.isEmpty ? "快手用户" : user
            )))
        }
        let pull = min(max(liveInt(dict["pullCycleSeconds"]), 1), 10)
        return Batch(
            cursor: liveStr(dict["cursor"]),
            pullDelay: TimeInterval(pull == 0 ? 3 : pull),
            messages: messages
        )
    }
}
