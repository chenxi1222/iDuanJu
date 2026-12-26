import Foundation
import Compression

/// 哔哩哔哩直播弹幕：WebSocket + 二进制包头协议。
///
/// 与 Simple Live / PureLive 的 bilibili 弹幕同源：
/// `room/v1/Danmu/getConf` 匿名取 token 与 host 列表，
/// `wss://{host}/sub` 鉴权（op 7）后收消息（op 5），
/// 30 秒心跳（op 2）。鉴权请求 protover=2（zlib 压缩），
/// 避免引入 brotli 解压依赖；明文包（ver 0/1）同样可解析。
/// host 轮换重连，直到取消。
///
/// 2026-12-26 本机实测协议本身通（getConf 匿名 code 0、
/// 鉴权回 op 8 code 0、zlib 包内 DANMU_MSG 正常），真机
/// 无弹幕的根因在时序：旧版 resume 后立刻 send 鉴权包，
/// socket 未打开时 send 失败并触发无限重连。斗鱼/虎牙
/// 都是 didOpen 后才发登录包，这里改成同款：鉴权与心跳
/// 都等 didOpen，8 秒未打开换下一个 host。
enum BilibiliDanmaku {
    static func start(roomId: String,
                      onMessage: @escaping (LiveDanmakuMessage) -> Void,
                      onStatus: @escaping (String) -> Void) -> LiveDanmakuConnection {
        let trimmed = roomId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onStatus("哔哩哔哩房间号为空")
            return LiveDanmakuConnection(onCancel: {})
        }
        let client = BilibiliDanmakuClient(roomId: trimmed, onMessage: onMessage, onStatus: onStatus)
        client.start()
        return LiveDanmakuConnection(onCancel: { client.cancel() })
    }
}

private final class BilibiliDanmakuClient: NSObject, URLSessionWebSocketDelegate {
    private let roomId: String
    private let onMessage: (LiveDanmakuMessage) -> Void
    private let onStatus: (String) -> Void

    private let queue = DispatchQueue(label: "stv.live.bilibili-danmaku")
    private let callbackQueue = DispatchQueue(label: "stv.live.bilibili-danmaku.callbacks")

    // Everything below is only touched on `queue`.
    private var cancelled = false
    private var generation = 0
    private var failures = 0
    private var hostIndex = 0
    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var heartbeatTimer: DispatchSourceTimer?
    /// 鉴权包等 didOpen 再发（见文件头注释）。
    private var pendingAuth: Data?
    private var opened = false

    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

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
            self.reportStatus("正在连接哔哩哔哩弹幕")
            self.connect(generation: self.generation)
        }
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelled = true
            self.generation += 1
            self.teardown()
        }
    }

    private func reportStatus(_ text: String) {
        callbackQueue.async { [onStatus] in onStatus(text) }
    }

    private func teardown() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        pendingAuth = nil
        opened = false
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func connect(generation gen: Int) {
        let roomId = self.roomId
        let hostIndex = self.hostIndex
        Task { [weak self] in
            guard let self else { return }
            do {
                let realId = try await BilibiliLive.resolveRoomId(roomId)
                let conf = try await Self.fetchConf(roomId: realId)
                guard !conf.hosts.isEmpty, !conf.token.isEmpty else {
                    throw LivePlatformError("哔哩哔哩弹幕配置为空")
                }
                let endpoint = conf.hosts[hostIndex % conf.hosts.count]
                self.queue.async {
                    guard !self.cancelled, self.generation == gen else { return }
                    self.openSocket(host: endpoint.host, port: endpoint.wssPort,
                                    roomId: realId, token: conf.token, generation: gen)
                }
            } catch {
                self.queue.async {
                    guard !self.cancelled, self.generation == gen else { return }
                    self.scheduleReconnect(generation: gen)
                }
            }
        }
    }

    private static func fetchConf(roomId: String) async throws
        -> (hosts: [(host: String, wssPort: Int)], token: String)
    {
        let resp = try await LiveHTTP.json(
            url: "https://api.live.bilibili.com/room/v1/Danmu/getConf?room_id=\(roomId)&platform=pc&player=web",
            headers: ["User-Agent": userAgent, "Referer": "https://live.bilibili.com/\(roomId)"])
        guard liveInt(resp["code"]) == 0 else {
            throw LivePlatformError("哔哩哔哩弹幕配置拉取失败")
        }
        let data = liveDict(resp["data"])
        var hosts = liveArray(data["host_server_list"]).compactMap {
            item -> (host: String, wssPort: Int)? in
            let host = liveStr(item["host"])
            guard !host.isEmpty else { return nil }
            let port = Int(liveInt(item["wss_port"]))
            return (host, port > 0 ? port : 443)
        }
        if hosts.isEmpty {
            let host = liveStr(data["host"])
            if !host.isEmpty { hosts = [(host, 443)] }
        }
        return (hosts, liveStr(data["token"]))
    }

    private func openSocket(host: String, port: Int, roomId: String,
                            token: String, generation gen: Int) {
        let authority = port == 443 ? host : "\(host):\(port)"
        guard let url = URL(string: "wss://\(authority)/sub") else {
            scheduleReconnect(generation: gen)
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://live.bilibili.com", forHTTPHeaderField: "Origin")
        request.setValue("https://live.bilibili.com/\(roomId)", forHTTPHeaderField: "Referer")

        let auth: [String: Any] = [
            "uid": 0,
            "roomid": Int64(roomId) ?? 0,
            "protover": 2,
            "platform": "web",
            "type": 2,
            "key": token,
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: auth) else {
            scheduleReconnect(generation: gen)
            return
        }
        pendingAuth = Self.packet(op: 7, body: body)
        opened = false

        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: .ephemeral, delegate: self,
                                 delegateQueue: delegateQueue)
        let task = session.webSocketTask(with: request)
        self.session = session
        self.task = task
        task.resume()
        receive(generation: gen)
        // 8 秒没打开就换下一个 host，别等满请求超时。
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, !self.cancelled, self.generation == gen,
                  !self.opened else { return }
            self.scheduleReconnect(generation: gen)
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        queue.async { [weak self] in
            guard let self, !self.cancelled, webSocketTask === self.task else { return }
            self.opened = true
            let gen = self.generation
            if let auth = self.pendingAuth {
                self.pendingAuth = nil
                webSocketTask.send(.data(auth)) { [weak self] error in
                    guard let self, error != nil else { return }
                    self.queue.async {
                        guard !self.cancelled, self.generation == gen else { return }
                        self.scheduleReconnect(generation: gen)
                    }
                }
            }
            // 鉴权后立刻一发心跳，之后 30 秒一发（网页端同款）。
            webSocketTask.send(.data(Self.packet(
                op: 2, body: Data("[object Object]".utf8)))) { _ in }
            self.startHeartbeat(generation: gen)
        }
    }

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
                    reason: Data?) {
        queue.async { [weak self] in
            guard let self, webSocketTask === self.task else { return }
            self.scheduleReconnect(generation: self.generation)
        }
    }

    private func startHeartbeat(generation gen: Int) {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            guard let self, !self.cancelled, self.generation == gen else { return }
            self.task?.send(.data(Self.packet(op: 2, body: Data("[object Object]".utf8)))) { _ in }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func receive(generation gen: Int) {
        task?.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.cancelled, self.generation == gen else { return }
                switch result {
                case .success(let message):
                    if case .data(let data) = message {
                        self.handlePackets(data, generation: gen)
                    }
                    self.receive(generation: gen)
                case .failure:
                    self.scheduleReconnect(generation: gen)
                }
            }
        }
    }

    private func scheduleReconnect(generation gen: Int) {
        guard !cancelled, generation == gen else { return }
        teardown()
        failures += 1
        hostIndex += 1
        if failures == 1 {
            reportStatus("哔哩哔哩弹幕断开，正在重连")
        }
        generation += 1
        let next = generation
        let delay = TimeInterval(1 << min(failures - 1, 3))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.cancelled, self.generation == next else { return }
            self.connect(generation: next)
        }
    }

    // MARK: - Packet protocol
    // Header (16 bytes, big-endian): packLen u32, headerLen u16,
    // ver u16, op u32, seq u32. op: 2 heartbeat, 3 heartbeat reply,
    // 5 message, 7 auth, 8 auth reply.

    private static func packet(op: UInt32, body: Data) -> Data {
        var data = Data()
        var packLen = UInt32(16 + body.count).bigEndian
        var headerLen = UInt16(16).bigEndian
        var ver = UInt16(1).bigEndian
        var opBE = op.bigEndian
        var seq = UInt32(1).bigEndian
        data.append(Data(bytes: &packLen, count: 4))
        data.append(Data(bytes: &headerLen, count: 2))
        data.append(Data(bytes: &ver, count: 2))
        data.append(Data(bytes: &opBE, count: 4))
        data.append(Data(bytes: &seq, count: 4))
        data.append(body)
        return data
    }

    private func handlePackets(_ data: Data, generation gen: Int) {
        var offset = 0
        let bytes = [UInt8](data)
        while offset + 16 <= bytes.count {
            let packLen = Int(Self.u32(bytes, offset))
            let headerLen = Int(Self.u16(bytes, offset + 4))
            let ver = Self.u16(bytes, offset + 6)
            let op = Self.u32(bytes, offset + 8)
            guard packLen >= headerLen, headerLen >= 16,
                  offset + packLen <= bytes.count else { break }
            let body = Data(bytes[(offset + headerLen)..<(offset + packLen)])
            offset += packLen

            switch op {
            case 8:
                // 鉴权回复 {"code":0} 才算连上；非 0（token 过期/
                // 房间不对）重连换 host 并重新拉 token。
                let reply = (try? JSONSerialization.jsonObject(with: body))
                    as? [String: Any]
                if liveInt(reply?["code"]) == 0 {
                    failures = 0
                    reportStatus("哔哩哔哩弹幕已连接")
                } else {
                    scheduleReconnect(generation: gen)
                    return
                }
            case 5:
                if ver == 2 {
                    if let inflated = Self.inflate(body) {
                        handlePackets(inflated, generation: gen)
                    }
                } else if ver == 0 || ver == 1 {
                    handleMessage(body)
                }
                // ver 3 (brotli) not requested; ignore if sent anyway.
            default:
                break
            }
        }
    }

    private func handleMessage(_ body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body),
              let dict = obj as? [String: Any] else { return }
        let cmd = liveStr(dict["cmd"])
        guard cmd.hasPrefix("DANMU_MSG") else { return }
        let info = dict["info"] as? [Any] ?? []
        guard info.count > 2, let text = info[1] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        var user = "哔哩哔哩用户"
        if let sender = info[2] as? [Any], sender.count > 1,
           let name = sender[1] as? String, !name.isEmpty {
            user = name
        }
        var colorHex = "#FFFFFF"
        if let meta = info[0] as? [Any], meta.count > 3 {
            let color = liveInt(meta[3])
            if color > 0 {
                colorHex = String(format: "#%06X", color & 0xFF_FFFF)
            }
        }
        let message = LiveDanmakuMessage(text: text, colorHex: colorHex, user: user)
        callbackQueue.async { [onMessage] in onMessage(message) }
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
    }

    /// zlib inflate via Compression framework. COMPRESSION_ZLIB is raw
    /// DEFLATE, so strip the 2-byte zlib header and 4-byte Adler trailer
    /// first; fall back to the full payload.
    private static func inflate(_ data: Data) -> Data? {
        let candidates: [Data] = data.count > 6
            ? [data.dropFirst(2).dropLast(4), data]
            : [data]
        for candidate in candidates {
            var capacity = max(candidate.count * 4, 65_536)
            for _ in 0..<4 {
                var dst = Data(count: capacity)
                let written = dst.withUnsafeMutableBytes { dstRaw -> Int in
                    guard let dstPtr = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    else { return 0 }
                    return candidate.withUnsafeBytes { srcRaw -> Int in
                        guard let srcPtr = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                        else { return 0 }
                        return compression_decode_buffer(
                            dstPtr, capacity, srcPtr, candidate.count, nil, COMPRESSION_ZLIB)
                    }
                }
                if written > 0, written < capacity {
                    dst.count = written
                    return dst
                }
                if written == 0 { break }
                capacity *= 4
            }
        }
        return nil
    }
}
