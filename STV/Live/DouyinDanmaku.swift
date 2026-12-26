import Foundation
import Compression
import JavaScriptCore

/// 抖音直播弹幕：webcast WSS + protobuf PushFrame。
///
/// 路径参考开源实现 DouyinLiveWebFetcher（saermart，AGPL-3.0）
/// 与 dycast 的协议观察，Swift 代码自写：
/// 1. GET live.douyin.com 拿 ttwid cookie；
/// 2. 固定参数拼 `wss://webcast100-ws-web-lq.douyin.com/
///    webcast/im/push/v2/`，参数子集拼串取 MD5 作 stub，
///    经网页端 frontierSign（webmssdk）算 signature；
/// 3. 收 PushFrame（protobuf），payload gzip 解压为 Response，
///    messages 里只取 WebcastChatMessage / EmojiChatMessage；
/// 4. need_ack 时回 ack（log_id + internal_ext），10 秒一发
///    PushFrame 心跳（payload_type=hb）。
///
/// signature 必须有：2026-12-26 本机实测无签名握手回
/// 415 DEVICE_BLOCKED，纯 X-Bogus 算法签名同样被拒，
/// frontierSign 签名握手 101 且聊天消息正常。frontierSign
/// 是混淆 JS（webmssdk 1.0.0.53，取自上述开源仓库的
/// sign.js），以资源文件 `douyin_sign.txt` 内置，
/// JavaScriptCore 执行 get_sign(md5)。房间号为 feed/分区
/// 给的 19 位 room_id；搜索直达的短号（web_rid）先抓
/// 直播间页解析 roomId。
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
    private var cancelled = false
    private var generation = 0
    private var failures = 0
    private var hostIndex = 0
    private var opened = false
    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var heartbeatTimer: DispatchSourceTimer?

    private static let hosts = [
        "webcast100-ws-web-lq.douyin.com",
        "webcast5-ws-web-hl.douyin.com",
        "webcast5-ws-web-lf.douyin.com",
    ]
    private static let userAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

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
            self.reportStatus("正在连接抖音弹幕")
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
        opened = false
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    // MARK: - Connect

    private func connect(generation gen: Int) {
        let roomId = self.roomId
        let host = Self.hosts[hostIndex % Self.hosts.count]
        Task { [weak self] in
            guard let self else { return }
            do {
                let ttwid = try await Self.fetchTTWID()
                let realRoomId = try await Self.resolveRoomId(roomId, ttwid: ttwid)
                let url = try Self.signedURL(host: host, roomId: realRoomId)
                self.queue.async {
                    guard !self.cancelled, self.generation == gen else { return }
                    self.openSocket(url: url, ttwid: ttwid, generation: gen)
                }
            } catch {
                self.queue.async {
                    guard !self.cancelled, self.generation == gen else { return }
                    self.scheduleReconnect(generation: gen)
                }
            }
        }
    }

    private func openSocket(url: URL, ttwid: String, generation gen: Int) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://live.douyin.com", forHTTPHeaderField: "Origin")
        request.setValue("ttwid=\(ttwid)", forHTTPHeaderField: "Cookie")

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
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, !self.cancelled, self.generation == gen,
                  !self.opened else { return }
            self.scheduleReconnect(generation: gen)
        }
    }

    private func scheduleReconnect(generation gen: Int) {
        guard !cancelled, generation == gen else { return }
        teardown()
        failures += 1
        hostIndex += 1
        if failures >= 2 {
            // 连败可能是 ttwid 过期/被风控，清缓存重拿。
            Self.ttwidLock.lock()
            Self.cachedTTWID = ""
            Self.ttwidLock.unlock()
        }
        if failures == 1 {
            reportStatus("抖音弹幕断开，正在重连")
        }
        generation += 1
        let next = generation
        let delay = TimeInterval(1 << min(failures - 1, 3))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.cancelled, self.generation == next else { return }
            self.connect(generation: next)
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        queue.async { [weak self] in
            guard let self, !self.cancelled, webSocketTask === self.task else { return }
            self.opened = true
            self.failures = 0
            self.reportStatus("抖音弹幕已连接")
            self.startHeartbeat(generation: self.generation)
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
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in
            guard let self, !self.cancelled, self.generation == gen else { return }
            // PushFrame{payload_type:"hb"}，参考实现以 WS ping 帧发，
            // URLSession 发不了带 payload 的 ping，改二进制帧。
            self.task?.send(.data(Self.pushFrame(payloadType: "hb"))) { _ in }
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
                        self.handleFrame(data, generation: gen)
                    }
                    self.receive(generation: gen)
                case .failure:
                    self.scheduleReconnect(generation: gen)
                }
            }
        }
    }

    // MARK: - ttwid / room id / signature

    /// ttwid 缓存一份，过期由重连时刷新（失败清缓存）。
    private static var cachedTTWID = ""
    private static let ttwidLock = NSLock()

    private static func fetchTTWID() async throws -> String {
        ttwidLock.lock()
        let cached = cachedTTWID
        ttwidLock.unlock()
        if !cached.isEmpty { return cached }
        let (_, http) = try await LiveHTTP.data(
            url: "https://live.douyin.com/",
            headers: ["User-Agent": userAgent])
        let setCookie = http?.value(forHTTPHeaderField: "Set-Cookie") ?? ""
        // ttwid 可能在重定向那一跳的 Set-Cookie 里，最终响应
        // 未必带；URLSession.shared 的 cookie 罐里也找一份。
        let jarTTWID = HTTPCookieStorage.shared.cookies?
            .first { $0.name == "ttwid" && $0.domain.contains("douyin.com") }?.value
        guard let ttwid = parseCookie("ttwid", in: setCookie) ?? jarTTWID,
              !ttwid.isEmpty else {
            throw LivePlatformError("抖音弹幕 ttwid 拉取失败")
        }
        ttwidLock.lock()
        cachedTTWID = ttwid
        ttwidLock.unlock()
        return ttwid
    }

    private static func parseCookie(_ name: String, in header: String) -> String? {
        for part in header.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            if pair.hasPrefix("\(name)=") {
                return String(pair.dropFirst(name.count + 1))
            }
        }
        // Set-Cookie 合并串里后续 cookie 前带逗号，上面已按 ; 切，
        // ttwid 一般是第一个；兜底正则再找一次。
        if let range = header.range(of: "\(name)=([^;,]+)",
                                     options: .regularExpression) {
            let hit = String(header[range])
            return String(hit.dropFirst(name.count + 1))
        }
        return nil
    }

    /// 19 位数字即 room_id 直接用；短号（web_rid）抓直播间页
    /// 解析转义 JSON 里的 roomId。
    private static func resolveRoomId(_ roomId: String, ttwid: String) async throws -> String {
        if roomId.count >= 15, roomId.allSatisfy(\.isNumber) { return roomId }
        let html = try await LiveHTTP.text(
            url: "https://live.douyin.com/\(LiveHTTP.enc(roomId))",
            headers: ["User-Agent": userAgent,
                      "Referer": "https://live.douyin.com/",
                      "Cookie": "ttwid=\(ttwid)"])
        for pattern in [#"roomId\\":\\"(\d+)\\""#, #""roomId":"(\d+)""#] {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(
                   in: html, range: NSRange(location: 0, length: (html as NSString).length)),
               match.numberOfRanges > 1 {
                return (html as NSString).substring(with: match.range(at: 1))
            }
        }
        throw LivePlatformError("抖音房间号解析失败")
    }

    private static func signedURL(host: String, roomId: String) throws -> URL {
        let uniqueId = String(UInt64.random(in: 1_000_000_000_000_000_000
                                             ... 9_999_999_999_999_999_999))
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let params: [(String, String)] = [
            ("app_name", "douyin_web"),
            ("version_code", "180800"),
            ("webcast_sdk_version", "1.0.14-beta.0"),
            ("update_version_code", "1.0.14-beta.0"),
            ("compress", "gzip"),
            ("device_platform", "web"),
            ("cookie_enabled", "true"),
            ("screen_width", "1536"),
            ("screen_height", "864"),
            ("browser_language", "zh-CN"),
            ("browser_platform", "Win32"),
            ("browser_name", "Mozilla"),
            ("browser_version", "5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"),
            ("browser_online", "true"),
            ("tz_name", "Asia/Shanghai"),
            ("cursor", "d-1_u-1_fh-\(uniqueId)_t-\(now)_r-1"),
            ("internal_ext", "internal_src:dim|wss_push_room_id:\(roomId)|wss_push_did:\(uniqueId)|first_req_ms:\(now)|fetch_time:\(now)|seq:1|wss_info:0-\(now)-0-0|wrds_v:\(uniqueId)"),
            ("host", "https://live.douyin.com"),
            ("aid", "6383"),
            ("live_id", "1"),
            ("did_rule", "3"),
            ("endpoint", "live_pc"),
            ("support_wrds", "1"),
            ("user_unique_id", uniqueId),
            ("im_path", "/webcast/im/fetch/"),
            ("identity", "audience"),
            ("need_persist_msg_count", "15"),
            ("insert_task_id", ""),
            ("live_reason", ""),
            ("room_id", roomId),
            ("heartbeatDuration", "0"),
        ]
        let map = Dictionary(params, uniquingKeysWith: { first, _ in first })
        let signKeys = ["live_id", "aid", "version_code", "webcast_sdk_version",
                        "room_id", "sub_room_id", "sub_channel_id", "did_rule",
                        "user_unique_id", "device_platform", "device_type",
                        "ac", "identity"]
        let stubSource = signKeys.map { "\($0)=\(map[$0] ?? "")" }.joined(separator: ",")
        let signature = try sign(stub: liveMD5Hex(stubSource))
        let query = (params + [("signature", signature)])
            .map { "\(LiveHTTP.enc($0.0))=\(LiveHTTP.enc($0.1))" }
            .joined(separator: "&")
        guard let url = URL(string: "wss://\(host)/webcast/im/push/v2/?\(query)") else {
            throw LivePlatformError("抖音弹幕地址无效")
        }
        return url
    }

    /// frontierSign：内置 webmssdk 脚本在 JavaScriptCore 里
    /// 执行 get_sign(md5)。上下文缓存一份、锁保护（JSContext
    /// 非线程安全）；脚本自带 document/window/navigator 桩，
    /// 这里补 setTimeout/localStorage/console 桩。
    private static var signContext: JSContext?
    private static let signLock = NSLock()

    private static func sign(stub: String) throws -> String {
        signLock.lock()
        defer { signLock.unlock() }
        if signContext == nil {
            guard let url = Bundle.main.url(forResource: "douyin_sign",
                                            withExtension: "txt"),
                  let script = try? String(contentsOf: url, encoding: .utf8),
                  let context = JSContext() else {
                throw LivePlatformError("抖音弹幕签名脚本缺失")
            }
            context.evaluateScript("""
                var setTimeout = function() { return 0; };
                var setInterval = function() { return 0; };
                var clearTimeout = function() {};
                var clearInterval = function() {};
                var localStorage = { getItem: function() { return null; },
                                     setItem: function() {},
                                     removeItem: function() {} };
                var console = { log: function() {}, warn: function() {},
                                error: function() {}, info: function() {},
                                debug: function() {} };
                """)
            context.evaluateScript(script)
            if let exception = context.exception {
                throw LivePlatformError(
                    "抖音弹幕签名脚本执行失败：\(exception.toString() ?? "")")
            }
            signContext = context
        }
        guard let fn = signContext?.objectForKeyedSubscript("get_sign"),
              !fn.isUndefined,
              let result = fn.call(withArguments: [stub])?.toString(),
              !result.isEmpty, result != "undefined" else {
            throw LivePlatformError("抖音弹幕签名生成失败")
        }
        return result
    }

    // MARK: - PushFrame / Response 解析（protobuf 手写）

    private func handleFrame(_ data: Data, generation gen: Int) {
        // PushFrame: log_id=2, payload=8（gzip 的 Response）。
        let frame = Proto.fields(data)
        guard let payload = frame.bytes(8), !payload.isEmpty,
              let inflated = Self.gunzip(payload) else { return }
        // Response: messages=1, internal_ext=5, need_ack=9。
        let response = Proto.fields(inflated)
        if response.varint(9) != 0 {
            let ack = Self.pushFrame(
                payloadType: "ack",
                payload: Data((response.string(5) ?? "").utf8),
                logId: frame.varint(2))
            task?.send(.data(ack)) { _ in }
        }
        for messageData in response.allBytes(1) {
            // Message: method=1, payload=2。
            let message = Proto.fields(messageData)
            guard let method = message.string(1),
                  let body = message.bytes(2) else { continue }
            switch method {
            case "WebcastChatMessage":
                // ChatMessage: user=2（nick_name=3）, content=3。
                let chat = Proto.fields(body)
                emit(text: chat.string(3),
                     user: chat.message(2)?.string(3))
            case "WebcastEmojiChatMessage":
                // EmojiChatMessage: user=2, default_content=5。
                let chat = Proto.fields(body)
                emit(text: chat.string(5),
                     user: chat.message(2)?.string(3))
            default:
                break
            }
        }
    }

    private func emit(text: String?, user: String?) {
        guard let text,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        let message = LiveDanmakuMessage(
            text: text, colorHex: "#FFFFFF",
            user: (user?.isEmpty == false) ? user! : "抖音用户")
        callbackQueue.async { [onMessage] in onMessage(message) }
    }

    /// PushFrame 编码：log_id=2（可选）, payload_type=7,
    /// payload=8（可选）。
    private static func pushFrame(payloadType: String,
                                  payload: Data = Data(),
                                  logId: UInt64 = 0) -> Data {
        var data = Data()
        if logId != 0 {
            data.append(0x10) // field 2, varint
            data.append(contentsOf: Proto.encodeVarint(logId))
        }
        data.append(0x3A) // field 7, length-delimited
        data.append(contentsOf: Proto.encodeVarint(UInt64(payloadType.utf8.count)))
        data.append(Data(payloadType.utf8))
        if !payload.isEmpty {
            data.append(0x42) // field 8, length-delimited
            data.append(contentsOf: Proto.encodeVarint(UInt64(payload.count)))
            data.append(payload)
        }
        return data
    }

    /// gzip 解压：剥 gzip 头（10 字节 + 可选字段）与尾 8 字节，
    /// 中间是 raw DEFLATE，Compression COMPRESSION_ZLIB 解。
    private static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1F, bytes[1] == 0x8B,
              bytes[2] == 8 else {
            // 不是 gzip 就原样试（服务端偶尔发明文）。
            return data
        }
        let flg = bytes[3]
        var offset = 10
        if flg & 0x04 != 0 { // FEXTRA
            guard offset + 2 <= bytes.count else { return nil }
            let xlen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + xlen
        }
        if flg & 0x08 != 0 { // FNAME
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flg & 0x10 != 0 { // FCOMMENT
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flg & 0x02 != 0 { offset += 2 } // FHCRC
        guard offset < bytes.count - 8 else { return nil }
        let deflate = Data(bytes[offset..<(bytes.count - 8)])
        var capacity = max(deflate.count * 4, 65_536)
        for _ in 0..<4 {
            var dst = Data(count: capacity)
            let written = dst.withUnsafeMutableBytes { dstRaw -> Int in
                guard let dstPtr = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                return deflate.withUnsafeBytes { srcRaw -> Int in
                    guard let srcPtr = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    else { return 0 }
                    return compression_decode_buffer(
                        dstPtr, capacity, srcPtr, deflate.count, nil, COMPRESSION_ZLIB)
                }
            }
            if written > 0, written < capacity {
                dst.count = written
                return dst
            }
            if written == 0 { return nil }
            capacity *= 4
        }
        return nil
    }
}

/// 最小 protobuf 读取：只认 varint / length-delimited /
/// 32 / 64 位定长，未知字段跳过。
private struct Proto {
    private var varints: [Int: [UInt64]] = [:]
    private var blobs: [Int: [Data]] = [:]

    static func fields(_ data: Data) -> Proto {
        var proto = Proto()
        let bytes = [UInt8](data)
        var i = 0
        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while i < bytes.count, shift < 64 {
                let byte = bytes[i]
                i += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
            }
            return nil
        }
        while i < bytes.count {
            guard let tag = readVarint() else { break }
            let number = Int(tag >> 3)
            switch tag & 7 {
            case 0:
                guard let value = readVarint() else { return proto }
                proto.varints[number, default: []].append(value)
            case 2:
                guard let length = readVarint(),
                      i + Int(length) <= bytes.count else { return proto }
                proto.blobs[number, default: []].append(
                    Data(bytes[i..<(i + Int(length))]))
                i += Int(length)
            case 5:
                guard i + 4 <= bytes.count else { return proto }
                i += 4
            case 1:
                guard i + 8 <= bytes.count else { return proto }
                i += 8
            default:
                return proto
            }
        }
        return proto
    }

    func varint(_ number: Int) -> UInt64 { varints[number]?.first ?? 0 }
    func bytes(_ number: Int) -> Data? { blobs[number]?.first }
    func allBytes(_ number: Int) -> [Data] { blobs[number] ?? [] }
    func string(_ number: Int) -> String? {
        bytes(number).flatMap { String(data: $0, encoding: .utf8) }
    }
    func message(_ number: Int) -> Proto? {
        bytes(number).map { Proto.fields($0) }
    }

    static func encodeVarint(_ value: UInt64) -> [UInt8] {
        var value = value
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            out.append(byte)
        } while value != 0
        return out
    }
}
