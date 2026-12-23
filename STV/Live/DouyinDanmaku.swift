import Foundation
import CryptoKit

/// 抖音直播弹幕：WebSocket + protobuf。
///
/// 移植自 PureLive `douyin_danmaku.dart`：连
/// `wss://webcast100-ws-web-{lq,hl}.douyin.com/webcast/im/push/v2/`，
/// query 带 X-Bogus 风格 signature（参数串 MD5 后再签名，见
/// `douyin_xbogus.dart`），帧为 protobuf PushFrame，payload 是
/// gzip 的 Response，只取 WebcastChatMessage 的 content 与昵称，
/// needAck 时回 ack 帧，10 秒一帧 hb 心跳。断线 3 秒重连并轮换
/// 两个边缘域名，直到取消。
enum DouyinDanmaku {
    static func start(roomId: String,
                      onMessage: @escaping (LiveDanmakuMessage) -> Void,
                      onStatus: @escaping (String) -> Void) -> LiveDanmakuConnection {
        let trimmed = roomId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onStatus("抖音房间号为空")
            return LiveDanmakuConnection(onCancel: {})
        }
        let client = DouyinDanmakuClient(roomId: trimmed, onMessage: onMessage, onStatus: onStatus)
        client.start()
        return LiveDanmakuConnection(onCancel: { client.cancel() })
    }
}

private final class DouyinDanmakuClient: NSObject, URLSessionWebSocketDelegate {
    private let roomId: String
    private let onMessage: (LiveDanmakuMessage) -> Void
    private let onStatus: (String) -> Void

    private let queue = DispatchQueue(label: "stv.live.douyin-danmaku")
    private let callbackQueue = DispatchQueue(label: "stv.live.douyin-danmaku.callbacks")

    // Everything below is only touched on `queue`.
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var heartbeatTimer: DispatchSourceTimer?
    private var cancelled = false
    private var generation = 0
    private var hostIndex = 0
    private var opened = false
    private var realRoomId = ""

    private static let hosts = [
        "webcast100-ws-web-lq.douyin.com",
        "webcast100-ws-web-hl.douyin.com",
    ]

    init(roomId: String,
         onMessage: @escaping (LiveDanmakuMessage) -> Void,
         onStatus: @escaping (String) -> Void) {
        self.roomId = roomId
        self.onMessage = onMessage
        self.onStatus = onStatus
        super.init()
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.cancelled else { return }
            self.generation += 1
            self.connect(generation: self.generation)
        }
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self, !self.cancelled else { return }
            self.cancelled = true
            self.generation += 1
            self.stopHeartbeat()
            self.task?.cancel(with: .goingAway, reason: nil)
            self.task = nil
            self.session?.invalidateAndCancel()
            self.session = nil
        }
    }

    private func reportStatus(_ text: String) {
        callbackQueue.async { [onStatus] in onStatus(text) }
    }

    // MARK: - Connection lifecycle (on `queue`)

    private func connect(generation gen: Int) {
        guard !cancelled, generation == gen else { return }
        reportStatus("正在连接抖音弹幕")
        let roomId = self.roomId
        let known = realRoomId
        Task { [weak self] in
            guard let self else { return }
            do {
                let realId = known.isEmpty
                    ? try await DouyinLive.resolveRealRoomId(roomId: roomId)
                    : known
                let cookie = await DouyinLive.cookie()
                self.queue.async {
                    guard !self.cancelled, self.generation == gen else { return }
                    self.realRoomId = realId
                    self.openSocket(realRoomId: realId, cookie: cookie, generation: gen)
                }
            } catch {
                self.queue.async {
                    guard !self.cancelled, self.generation == gen else { return }
                    self.reportStatus("抖音弹幕连接失败，正在重连")
                    self.scheduleReconnect(generation: gen)
                }
            }
        }
    }

    private func openSocket(realRoomId: String, cookie: String, generation gen: Int) {
        let host = Self.hosts[hostIndex % Self.hosts.count]
        hostIndex += 1
        opened = false
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        let userId = DouyinLive.userUniqueId
        let params: [(String, String)] = [
            ("app_name", "douyin_web"),
            ("version_code", "180800"),
            ("webcast_sdk_version", "1.0.15"),
            ("update_version_code", "1.0.15"),
            ("compress", "gzip"),
            ("cursor", "h-1_t-\(ts)_r-1_d-1_u-1"),
            ("host", "https://live.douyin.com"),
            ("aid", "6383"),
            ("live_id", "1"),
            ("did_rule", "3"),
            ("debug", "false"),
            ("maxCacheMessageNumber", "20"),
            ("endpoint", "live_pc"),
            ("support_wrds", "1"),
            ("im_path", "/webcast/im/fetch/"),
            ("user_unique_id", userId),
            ("device_platform", "web"),
            ("cookie_enabled", "true"),
            ("screen_width", "1920"),
            ("screen_height", "1080"),
            ("browser_language", "zh-CN"),
            ("browser_platform", "Win32"),
            ("browser_name", "Mozilla"),
            ("browser_version",
             "5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"),
            ("browser_online", "true"),
            ("tz_name", "Asia/Shanghai"),
            ("identity", "audience"),
            ("room_id", realRoomId),
            ("need_persist_msg_count", "15"),
            ("heartbeatDuration", "0"),
            ("signature", Self.signature(roomId: realRoomId, userId: userId)),
        ]
        let query = params.map { "\(LiveHTTP.enc($0.0))=\(LiveHTTP.enc($0.1))" }
            .joined(separator: "&")
        guard let url = URL(string: "wss://\(host)/webcast/im/push/v2/?\(query)") else {
            scheduleReconnect(generation: gen)
            return
        }
        if session == nil {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            let delegateQueue = OperationQueue()
            delegateQueue.maxConcurrentOperationCount = 1
            session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        }
        guard let session else {
            scheduleReconnect(generation: gen)
            return
        }
        var request = URLRequest(url: url)
        request.setValue(DouyinLive.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://live.douyin.com", forHTTPHeaderField: "Origin")
        request.setValue("https://live.douyin.com/\(DouyinLive.webRid(of: roomId))",
                         forHTTPHeaderField: "Referer")
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let newTask = session.webSocketTask(with: request)
        task = newTask
        newTask.resume()
        receiveLoop(task: newTask, generation: gen)
        // 握手超时看门狗：8 秒没打开就换下一个边缘域名重连。
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, !self.cancelled, self.generation == gen, !self.opened else { return }
            self.task?.cancel(with: .goingAway, reason: nil)
            self.scheduleReconnect(generation: gen)
        }
    }

    private func scheduleReconnect(generation gen: Int) {
        stopHeartbeat()
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, !self.cancelled, self.generation == gen else { return }
            self.generation += 1
            self.connect(generation: self.generation)
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask, generation gen: Int) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard !self.cancelled, self.generation == gen, self.task === task else { return }
                switch result {
                case .success(let message):
                    if case .data(let data) = message {
                        self.decodeFrame(data, task: task)
                    }
                    self.receiveLoop(task: task, generation: gen)
                case .failure:
                    self.reportStatus("抖音弹幕断开，正在重连")
                    self.scheduleReconnect(generation: gen)
                }
            }
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        queue.async { [weak self] in
            guard let self, !self.cancelled, self.task === webSocketTask else { return }
            self.opened = true
            self.reportStatus("抖音弹幕已连接")
            self.sendFrame(task: webSocketTask, payloadType: "hb", logId: 0, payload: Data())
            self.startHeartbeat(task: webSocketTask)
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        queue.async { [weak self] in
            guard let self, !self.cancelled, self.task === webSocketTask else { return }
            self.reportStatus("抖音弹幕断开，正在重连")
            self.scheduleReconnect(generation: self.generation)
        }
    }

    private func startHeartbeat(task: URLSessionWebSocketTask) {
        stopHeartbeat()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in
            guard let self, !self.cancelled, self.task === task else { return }
            self.sendFrame(task: task, payloadType: "hb", logId: 0, payload: Data())
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func stopHeartbeat() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    // MARK: - Protobuf frame

    /// PushFrame: 2=logId varint, 7=payloadType string, 8=payload bytes。
    private func sendFrame(task: URLSessionWebSocketTask, payloadType: String,
                           logId: UInt64, payload: Data) {
        var frame = Data()
        if logId != 0 {
            frame.append(Self.varintField(2, logId))
        }
        frame.append(Self.bytesField(7, Data(payloadType.utf8)))
        if !payload.isEmpty {
            frame.append(Self.bytesField(8, payload))
        }
        task.send(.data(frame)) { _ in }
    }

    private static func varintField(_ field: UInt64, _ value: UInt64) -> Data {
        var out = Data()
        appendVarint(&out, (field << 3) | 0)
        appendVarint(&out, value)
        return out
    }

    private static func bytesField(_ field: UInt64, _ value: Data) -> Data {
        var out = Data()
        appendVarint(&out, (field << 3) | 2)
        appendVarint(&out, UInt64(value.count))
        out.append(value)
        return out
    }

    private static func appendVarint(_ out: inout Data, _ value: UInt64) {
        var v = value
        while v >= 0x80 {
            out.append(UInt8(truncatingIfNeeded: v) | 0x80)
            v >>= 7
        }
        out.append(UInt8(truncatingIfNeeded: v))
    }

    /// PushFrame -> (gzip) Response -> messagesList[]，
    /// 只取 WebcastChatMessage；needAck 回 ack（logId + internalExt）。
    private func decodeFrame(_ data: Data, task: URLSessionWebSocketTask) {
        var logId: UInt64 = 0
        var payload = Data()
        var encoding = ""
        for field in ProtoReader.fields(data) {
            switch field.number {
            case 2: logId = field.varint
            case 6: encoding = String(decoding: field.bytes, as: UTF8.self)
            case 8: payload = field.bytes
            default: break
            }
        }
        guard !payload.isEmpty else { return }
        let isGzip = encoding.lowercased() == "gzip"
            || (payload.count >= 2 && payload[0] == 0x1f && payload[1] == 0x8b)
        let body = isGzip ? (LiveEPG.gunzip(payload) ?? payload) : payload

        var needAck = false
        var internalExt = Data()
        var messages: [(method: String, payload: Data)] = []
        for field in ProtoReader.fields(body) {
            switch field.number {
            case 1:
                var method = ""
                var msgPayload = Data()
                for inner in ProtoReader.fields(field.bytes) {
                    if inner.number == 1 {
                        method = String(decoding: inner.bytes, as: UTF8.self)
                    } else if inner.number == 2 {
                        msgPayload = inner.bytes
                    }
                }
                messages.append((method, msgPayload))
            case 5: internalExt = field.bytes
            case 9: needAck = field.varint != 0
            default: break
            }
        }
        if needAck {
            sendFrame(task: task, payloadType: "ack", logId: logId, payload: internalExt)
        }
        for message in messages where message.method == "WebcastChatMessage" {
            // ChatMessage: 2=user{3=nickName}, 3=content
            var content = ""
            var nick = ""
            for field in ProtoReader.fields(message.payload) {
                if field.number == 3 {
                    content = String(decoding: field.bytes, as: UTF8.self)
                } else if field.number == 2 {
                    for inner in ProtoReader.fields(field.bytes) where inner.number == 3 {
                        nick = String(decoding: inner.bytes, as: UTF8.self)
                    }
                }
            }
            let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let value = LiveDanmakuMessage(
                text: text, colorHex: "#FFFFFF",
                user: nick.isEmpty ? "抖音用户" : nick)
            callbackQueue.async { [onMessage = self.onMessage] in onMessage(value) }
        }
    }

    // MARK: - Signature (douyin_xbogus.dart)

    private static func signature(roomId: String, userId: String) -> String {
        let params: [(String, String)] = [
            ("live_id", "1"), ("aid", "6383"), ("version_code", "180800"),
            ("webcast_sdk_version", "1.0.15"), ("room_id", roomId),
            ("sub_room_id", ""), ("sub_channel_id", ""), ("did_rule", "3"),
            ("user_unique_id", userId), ("device_platform", "web"),
            ("device_type", ""), ("ac", ""), ("identity", "audience"),
        ]
        let joined = params.map { "\($0.0)=\($0.1)" }.joined(separator: ",")
        return generateXBogus(md5Hex: liveMD5Hex(joined), counter: 1)
    }

    private static func generateXBogus(md5Hex: String, counter: Int) -> String {
        let alphabet = Array("Dkdpgh4ZKsQB80/Mfvw36XI1R25+WUAlEi7NLboqYTOPuzmFjJnryx9HVGcaStCe")
        let standard = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        var lookup: [Character: Character] = [:]
        for i in 0..<64 { lookup[standard[i]] = alphabet[i] }

        // md5Last2: hex 还原 16 字节再 MD5，取最后 2 字节。
        var md5Bytes: [UInt8] = []
        var idx = md5Hex.startIndex
        while idx < md5Hex.endIndex {
            let next = md5Hex.index(idx, offsetBy: 2)
            md5Bytes.append(UInt8(md5Hex[idx..<next], radix: 16) ?? 0)
            idx = next
        }
        let digest = Array(Insecure.MD5.hash(data: Data(md5Bytes)))
        let tail: [UInt8] = digest.count >= 16 ? [digest[14], digest[15]] : [0, 0]

        let random1 = Int.random(in: 0..<256)
        let random2 = Int.random(in: 0..<255)
        let header = 0x40 | (random1 & 0x1f)
        var payload: [Int] = [
            counter & 0x3f, 0, 1, 0x0e,
            0x45, 0x3f, // emptyMd5Bytes
            Int(tail[0]), Int(tail[1]),
            random2, 0,
        ]
        var checksum = 0
        for i in 0..<9 { checksum ^= payload[i] }
        payload[9] = checksum

        // RC4，单字节 key = random2。
        var s = Array(0...255)
        var j = 0
        for i in 0..<256 {
            j = (j + s[i] + random2) & 0xff
            s.swapAt(i, j)
        }
        var ii = 0
        j = 0
        for k in 0..<payload.count {
            ii = (ii + 1) & 0xff
            j = (j + s[ii]) & 0xff
            s.swapAt(ii, j)
            payload[k] ^= s[(s[ii] + s[j]) & 0xff]
        }

        var finalData = [header, random2]
        finalData += payload
        var out = ""
        var i = 0
        while i < finalData.count {
            let b0 = finalData[i], b1 = finalData[i + 1], b2 = finalData[i + 2]
            out.append(lookup[standard[(b0 >> 2) & 0x3f]] ?? "A")
            out.append(lookup[standard[((b0 << 4) | (b1 >> 4)) & 0x3f]] ?? "A")
            out.append(lookup[standard[((b1 << 2) | (b2 >> 6)) & 0x3f]] ?? "A")
            out.append(lookup[standard[b2 & 0x3f]] ?? "A")
            i += 3
        }
        return out
    }
}

/// 极简 protobuf 读取：只认 varint(0) 与 length-delimited(2)，
/// 其余 wire type 按长度跳过，解析失败即停（不抛错不断连）。
private enum ProtoReader {
    struct Field {
        let number: Int
        let varint: UInt64
        let bytes: Data
    }

    static func fields(_ data: Data) -> [Field] {
        let bytes = [UInt8](data)
        var result: [Field] = []
        var pos = 0
        func readVarint() -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while pos < bytes.count {
                let b = bytes[pos]
                pos += 1
                value |= UInt64(b & 0x7f) << shift
                if b & 0x80 == 0 { return value }
                shift += 7
                if shift >= 64 { return nil }
            }
            return nil
        }
        while pos < bytes.count {
            guard let tag = readVarint() else { break }
            let number = Int(tag >> 3)
            switch tag & 7 {
            case 0:
                guard let v = readVarint() else { return result }
                result.append(Field(number: number, varint: v, bytes: Data()))
            case 2:
                guard let len = readVarint(), pos + Int(len) <= bytes.count else {
                    return result
                }
                result.append(Field(
                    number: number, varint: 0,
                    bytes: Data(bytes[pos..<(pos + Int(len))])))
                pos += Int(len)
            case 1:
                guard pos + 8 <= bytes.count else { return result }
                pos += 8
            case 5:
                guard pos + 4 <= bytes.count else { return result }
                pos += 4
            default:
                return result
            }
        }
        return result
    }
}
