import Foundation

/// Huya （虎牙） live danmaku over WebSocket.
///
/// Ported from Simple Live `simple_live_core`
/// (`lib/src/danmaku/huya_danmaku.dart` + `huya_site.dart` room info +
/// `lib/src/model/tars/huya_danmaku.dart`): fetches the mobile room
/// page `https://m.huya.com/<profileRoom>`, extracts `lChannelId`
/// (topSid), `lSubChannelId` (subSid) and `lYyid` (ayyuid) from the
/// embedded `HNF_GLOBAL_INIT` data, then connects to
/// `wss://cdnws.api.huya.com` (rotating with the verified alternate
/// `wss://wsapi.huya.com`, used by IINA+; both accept the same TARS
/// registration and push uri 1400 chat) and registers with a TARS-encoded
/// WSUserInfo. A fixed heartbeat blob is sent every 60 seconds.
///
/// Wire format is Tencent TARS: each field is a head byte
/// `(tag << 4) | type` (tag 15 escapes to a following tag byte)
/// followed by the value; integers use the smallest of
/// int8/int16/int32/int64, with type 12 for zero. Types used here:
/// 0-3 int, 4 float, 5 double, 6 string1, 7 string4, 8 map, 9 list,
/// 10 struct begin, 11 struct end, 12 zero, 13 simple list (byte
/// array: element head, TARS-int length, raw bytes).
///
/// Registration packet: outer struct {0: 1, 1: <bytes>} where the
/// inner bytes are WSUserInfo {0: ayyuid, 1: true, 2: "", 3: "",
/// 4: topSid, 5: subSid, 6: 0, 7: 0}. (The Dart original passes
/// topSid for both 4 and 5; they are equal in practice -- both are
/// the presenter uid -- so subSid with a topSid fallback matches it
/// whenever the page reports them equal.)
///
/// Server pushes are outer structs with field 0 == 7 and field 1 a
/// byte array holding HYPushMessage {0: pushType, 1: uri, 2: msg,
/// 3: protocolType}. uri 1400 is a chat message: msg holds HYMessage
/// {0: userInfo {2: nickName}, 3: content, 6: bulletFormat
/// {0: fontColor}}; fontColor <= 0 means white, otherwise it is an
/// RGB integer. uri 8006 (online count) and everything else is
/// ignored, as in the Dart original.
///
/// Verified live against a broadcasting room: the mobile page yields
/// the three ids, and after registration the server sends pushes
/// including uri 8006 and uri 1400 chat messages with user, color
/// and text decoded as above.
///
/// Disconnects reconnect with exponential backoff (3s doubling to a
/// 30s cap, ±20% jitter; reset on open and on any received message),
/// rotating endpoints each attempt. Room ids are cached, so
/// reconnects go straight to the WebSocket, until the returned
/// connection is cancelled.
enum HuyaDanmaku {
    static func start(roomId: String,
                      onMessage: @escaping (LiveDanmakuMessage) -> Void,
                      onStatus: @escaping (String) -> Void) -> LiveDanmakuConnection {
        let trimmed = roomId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onStatus("虎牙房间号为空")
            return LiveDanmakuConnection(onCancel: {})
        }
        let client = HuyaDanmakuClient(roomId: trimmed, onMessage: onMessage, onStatus: onStatus)
        client.start()
        return LiveDanmakuConnection(onCancel: { client.cancel() })
    }
}

/// One running Huya danmaku connection. All mutable state is confined
/// to `queue`; user callbacks are delivered on a separate serial queue
/// so a slow consumer cannot stall heartbeats or reconnects, and so
/// calling `cancel()` from inside a callback cannot deadlock.
private final class HuyaDanmakuClient: NSObject, URLSessionWebSocketDelegate {
    private let roomId: String
    private let onMessage: (LiveDanmakuMessage) -> Void
    private let onStatus: (String) -> Void

    private let queue = DispatchQueue(label: "stv.live.huya-danmaku")
    private let callbackQueue = DispatchQueue(label: "stv.live.huya-danmaku.callbacks")

    // Everything below is only touched on `queue`.
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var heartbeatTimer: DispatchSourceTimer?
    private var reconnectWorkItem: DispatchWorkItem?
    private var cancelled = false
    private var reconnectPending = false
    private var opened = false
    private var generation = 0
    /// Consecutive failed/disconnected attempts since the last open or
    /// received message; drives the exponential reconnect backoff.
    private var reconnectAttempt = 0
    /// Next entry of `endpoints` to try; advances on every WebSocket
    /// attempt so a dead endpoint is not retried back to back.
    private var endpointIndex = 0
    /// (ayyuid, topSid, subSid) from the room page; fetched once.
    private var roomArgs: (ayyuid: Int64, topSid: Int64, subSid: Int64)?

    private static let heartbeatInterval: TimeInterval = 60
    private static let baseReconnectDelay: TimeInterval = 3
    private static let maxReconnectDelay: TimeInterval = 30
    /// Primary is the Simple Live endpoint; the alternate is the one
    /// IINA+ uses. Both were verified live (101 upgrade, registration
    /// ack, uri 1400 pushes) against a broadcasting room.
    private static let endpoints = [
        "wss://cdnws.api.huya.com",
        "wss://wsapi.huya.com",
    ]
    /// Fixed heartbeat blob from the Dart original
    /// (base64 `ABQdAAwsNgBM`): command 20 with an empty payload.
    private static let heartbeatData = Data([0x00, 0x14, 0x1D, 0x00, 0x0C, 0x2C, 0x36, 0x00, 0x4C])
    /// Mobile-page fingerprint used by the Dart original
    /// (`PlatformIdentity.huyaUserAgent`).
    private static let userAgent =
        "Mozilla/5.0 (Linux; Android 11; Pixel 5) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/90.0.4430.91 Mobile Safari/537.36 Edg/117.0.0.0"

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
            guard let self = self else { return }
            self.connect()
        }
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self = self, !self.cancelled else { return }
            self.cancelled = true
            self.generation += 1
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            self.stopHeartbeat()
            self.task?.cancel(with: .goingAway, reason: nil)
            self.task = nil
            self.session?.invalidateAndCancel()
            self.session = nil
        }
    }

    // MARK: - Connection lifecycle (on `queue`)

    private func connect() {
        guard !cancelled else { return }
        reconnectPending = false
        generation += 1
        let gen = generation
        if session == nil {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            let delegateQueue = OperationQueue()
            delegateQueue.maxConcurrentOperationCount = 1
            session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        }
        guard let session = session else {
            scheduleReconnect(generation: gen)
            return
        }
        guard roomArgs != nil else {
            fetchRoomArgs(session: session, generation: gen)
            return
        }
        openWebSocket(session: session, generation: gen)
    }

    /// Reads topSid/subSid/ayyuid from the mobile room page. The Dart
    /// original parses the whole `HNF_GLOBAL_INIT` JSON; the three ids
    /// it needs appear verbatim as `lChannelId` / `lSubChannelId` /
    /// `lYyid`, so a targeted scan is enough and survives unrelated
    /// page-structure changes.
    private func fetchRoomArgs(session: URLSession, generation gen: Int) {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "m.huya.com"
        components.path = "/" + roomId
        guard let url = components.url else {
            scheduleReconnect(generation: gen)
            return
        }
        reportStatus("正在获取虎牙房间信息")
        var request = URLRequest(url: url)
        request.setValue(HuyaDanmakuClient.userAgent, forHTTPHeaderField: "User-Agent")
        let dataTask = session.dataTask(with: request) { [weak self] data, _, _ in
            guard let self = self else { return }
            self.queue.async {
                guard !self.cancelled, gen == self.generation else { return }
                let html = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let topSid = HuyaDanmakuClient.extractId(pattern: "lChannelId\":([0-9]+)", from: html)
                let subSid = HuyaDanmakuClient.extractId(pattern: "lSubChannelId\":([0-9]+)", from: html)
                let ayyuid = HuyaDanmakuClient.extractId(pattern: "lYyid\":([0-9]+)", from: html)
                guard topSid > 0 else {
                    self.reportStatus("获取虎牙房间信息失败")
                    self.scheduleReconnect(generation: gen)
                    return
                }
                self.roomArgs = (ayyuid: ayyuid,
                                 topSid: topSid,
                                 subSid: subSid > 0 ? subSid : topSid)
                self.openWebSocket(session: session, generation: gen)
            }
        }
        dataTask.resume()
    }

    private func openWebSocket(session: URLSession, generation gen: Int) {
        guard !cancelled, gen == generation else { return }
        let endpoint = HuyaDanmakuClient.endpoints[
            endpointIndex % HuyaDanmakuClient.endpoints.count]
        endpointIndex += 1
        guard let url = URL(string: endpoint) else {
            scheduleReconnect(generation: gen)
            return
        }
        reportStatus("正在连接虎牙弹幕")
        let newTask = session.webSocketTask(with: url)
        task = newTask
        opened = false
        newTask.resume()
        receiveLoop(task: newTask, generation: gen)
        // Connect timeout like the fork's WebSocket util (10s default):
        // a half-open socket otherwise sits silent until request timeout.
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self = self, !self.cancelled, gen == self.generation, !self.opened else { return }
            self.scheduleReconnect(generation: gen)
        }
    }

    /// 3s → 6s → 12s → 24s → 30s cap, with ±20% jitter so many
    /// clients (or rooms) do not retry in lockstep after an outage.
    private func nextReconnectDelay() -> TimeInterval {
        let exponent = Double(min(reconnectAttempt, 4))
        let base = min(HuyaDanmakuClient.maxReconnectDelay,
                       HuyaDanmakuClient.baseReconnectDelay * pow(2, exponent))
        reconnectAttempt += 1
        return base * Double.random(in: 0.8...1.2)
    }

    private func scheduleReconnect(generation gen: Int) {
        guard !cancelled, gen == generation, !reconnectPending else { return }
        reconnectPending = true
        stopHeartbeat()
        task?.cancel(with: .abnormalClosure, reason: nil)
        task = nil
        let delay = nextReconnectDelay()
        reportStatus("虎牙弹幕已断开，\(max(1, Int(delay.rounded()))) 秒后重连")
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.reconnectWorkItem = nil
            self.connect()
        }
        reconnectWorkItem = workItem
        queue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func receiveLoop(task: URLSessionWebSocketTask, generation gen: Int) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            self.queue.async {
                guard !self.cancelled, gen == self.generation else { return }
                switch result {
                case .success(let message):
                    self.reconnectAttempt = 0
                    if case .data(let data) = message {
                        self.handle(data: data)
                    }
                    self.receiveLoop(task: task, generation: gen)
                case .failure:
                    self.scheduleReconnect(generation: gen)
                }
            }
        }
    }

    private func send(data: Data, generation gen: Int) {
        guard let task = task else { return }
        task.send(.data(data)) { [weak self] error in
            guard let self = self, error != nil else { return }
            self.queue.async {
                self.scheduleReconnect(generation: gen)
            }
        }
    }

    private func startHeartbeat(generation gen: Int) {
        stopHeartbeat()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + HuyaDanmakuClient.heartbeatInterval,
                       repeating: HuyaDanmakuClient.heartbeatInterval)
        timer.setEventHandler { [weak self] in
            guard let self = self, !self.cancelled, gen == self.generation else { return }
            self.send(data: HuyaDanmakuClient.heartbeatData, generation: gen)
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func stopHeartbeat() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    private func reportStatus(_ status: String) {
        let onStatus = self.onStatus
        callbackQueue.async { onStatus(status) }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        queue.async { [weak self] in
            guard let self = self, !self.cancelled, webSocketTask === self.task,
                  let args = self.roomArgs else { return }
            self.opened = true
            self.reconnectAttempt = 0
            let gen = self.generation
            let joinData = HuyaDanmakuClient.encodeJoin(ayyuid: args.ayyuid,
                                                        topSid: args.topSid,
                                                        subSid: args.subSid)
            self.send(data: joinData, generation: gen)
            self.startHeartbeat(generation: gen)
            self.reportStatus("虎牙弹幕已连接")
        }
    }

    func urlSession(_ session: URLSession,
                    webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
                    reason: Data?) {
        queue.async { [weak self] in
            guard let self = self, webSocketTask === self.task else { return }
            self.scheduleReconnect(generation: self.generation)
        }
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        queue.async { [weak self] in
            guard let self = self, session === self.session else { return }
            self.session = nil
            // A fresh session is created by the next connect().
            self.scheduleReconnect(generation: self.generation)
        }
    }

    // MARK: - Room page scanning

    private static func extractId(pattern: String, from html: String) -> Int64 {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        let range = NSRange(html.startIndex..., in: html)
        guard let match = regex.firstMatch(in: html, range: range),
              match.numberOfRanges > 1,
              let group = Range(match.range(at: 1), in: html) else { return 0 }
        return Int64(html[group]) ?? 0
    }

    // MARK: - Message decoding

    private func handle(data: Data) {
        guard let outer = HuyaTarsReader.parseStruct(data),
              outer[0]?.intValue == 7,
              let pushData = outer[1]?.bytesValue,
              let push = HuyaTarsReader.parseStruct(pushData),
              push[1]?.intValue == 1400,
              let msgData = push[2]?.bytesValue,
              let msg = HuyaTarsReader.parseStruct(msgData),
              let text = msg[3]?.stringValue, !text.isEmpty else { return }
        let user = msg[0]?.structValue?[2]?.stringValue ?? ""
        let fontColor = msg[6]?.structValue?[0]?.intValue ?? 0
        let message = LiveDanmakuMessage(text: text,
                                         colorHex: HuyaDanmakuClient.colorHex(fontColor: fontColor),
                                         user: user)
        let onMessage = self.onMessage
        callbackQueue.async { onMessage(message) }
    }

    /// `fontColor <= 0` is white; otherwise the low 24 bits are RGB
    /// (the Dart original drops a leading alpha byte the same way).
    private static func colorHex(fontColor: Int64) -> String {
        guard fontColor > 0 else { return "#FFFFFF" }
        return String(format: "#%06X", Int(fontColor & 0xFFFFFF))
    }

    // MARK: - Registration packet

    private static func encodeJoin(ayyuid: Int64, topSid: Int64, subSid: Int64) -> Data {
        var inner = Data()
        HuyaTarsWriter.writeInt(ayyuid, tag: 0, to: &inner)
        HuyaTarsWriter.writeInt(1, tag: 1, to: &inner) // anonymous
        HuyaTarsWriter.writeString("", tag: 2, to: &inner) // guid
        HuyaTarsWriter.writeString("", tag: 3, to: &inner) // token
        HuyaTarsWriter.writeInt(topSid, tag: 4, to: &inner)
        HuyaTarsWriter.writeInt(subSid, tag: 5, to: &inner)
        HuyaTarsWriter.writeInt(0, tag: 6, to: &inner)
        HuyaTarsWriter.writeInt(0, tag: 7, to: &inner)
        var outer = Data()
        HuyaTarsWriter.writeInt(1, tag: 0, to: &outer) // register command
        HuyaTarsWriter.writeBytes(inner, tag: 1, to: &outer)
        return outer
    }
}

// MARK: - Minimal TARS codec

/// Generic TARS value; only the shapes Huya pushes need are surfaced,
/// everything else is still parsed (and skipped) so unknown fields in
/// a struct never break decoding of the fields after them.
private enum HuyaTarsValue {
    case int(Int64)
    case double(Double)
    case string(String)
    case bytes(Data)
    case list([HuyaTarsValue])
    case map([(HuyaTarsValue, HuyaTarsValue)])
    case `struct`([Int: HuyaTarsValue])

    var intValue: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var bytesValue: Data? {
        if case .bytes(let value) = self { return value }
        return nil
    }

    var structValue: [Int: HuyaTarsValue]? {
        if case .struct(let value) = self { return value }
        return nil
    }
}

private struct HuyaTarsReader {
    private let bytes: [UInt8]
    private var offset = 0

    /// Parses a top-level TARS struct (fields until struct-end or the
    /// end of the buffer). Returns nil on any malformed input.
    static func parseStruct(_ data: Data) -> [Int: HuyaTarsValue]? {
        var reader = HuyaTarsReader(bytes: [UInt8](data))
        return reader.readStructFields(depth: 0)
    }

    private mutating func readByte() -> UInt8? {
        guard offset < bytes.count else { return nil }
        let value = bytes[offset]
        offset += 1
        return value
    }

    private mutating func readBytes(count: Int) -> [UInt8]? {
        guard count >= 0, offset + count <= bytes.count else { return nil }
        let value = Array(bytes[offset..<(offset + count)])
        offset += count
        return value
    }

    private mutating func readHead() -> (tag: Int, type: Int)? {
        guard let head = readByte() else { return nil }
        let type = Int(head & 0x0F)
        var tag = Int(head >> 4)
        if tag == 15 {
            guard let tagByte = readByte() else { return nil }
            tag = Int(tagByte)
        }
        return (tag: tag, type: type)
    }

    private mutating func readStructFields(depth: Int) -> [Int: HuyaTarsValue]? {
        guard depth <= 16 else { return nil }
        var fields: [Int: HuyaTarsValue] = [:]
        while offset < bytes.count {
            guard let head = readHead() else { return nil }
            if head.type == 11 { break } // struct end
            guard let value = readValue(type: head.type, depth: depth) else { return nil }
            fields[head.tag] = value
        }
        return fields
    }

    /// Map/list/simple-list sizes are a TARS int field with tag 0.
    private mutating func readSize() -> Int? {
        guard let head = readHead(),
              let value = readValue(type: head.type, depth: 16),
              let size = value.intValue,
              size >= 0, size <= Int64(bytes.count) else { return nil }
        return Int(size)
    }

    private mutating func readValue(type: Int, depth: Int) -> HuyaTarsValue? {
        switch type {
        case 0, 1, 2, 3:
            let count = [1, 2, 4, 8][type]
            guard let raw = readBytes(count: count) else { return nil }
            var value: Int64 = raw[0] & 0x80 != 0 ? -1 : 0 // sign-extend
            for byte in raw {
                value = (value << 8) | Int64(byte)
            }
            return .int(value)
        case 4:
            guard let raw = readBytes(count: 4) else { return nil }
            var bits: UInt32 = 0
            for byte in raw { bits = (bits << 8) | UInt32(byte) }
            return .double(Double(Float(bitPattern: bits)))
        case 5:
            guard let raw = readBytes(count: 8) else { return nil }
            var bits: UInt64 = 0
            for byte in raw { bits = (bits << 8) | UInt64(byte) }
            return .double(Double(bitPattern: bits))
        case 6:
            guard let length = readByte(),
                  let raw = readBytes(count: Int(length)) else { return nil }
            return .string(String(decoding: raw, as: UTF8.self))
        case 7:
            guard let rawLength = readBytes(count: 4) else { return nil }
            var length = 0
            for byte in rawLength { length = (length << 8) | Int(byte) }
            guard let raw = readBytes(count: length) else { return nil }
            return .string(String(decoding: raw, as: UTF8.self))
        case 8:
            guard let size = readSize() else { return nil }
            var pairs: [(HuyaTarsValue, HuyaTarsValue)] = []
            for _ in 0..<size {
                guard let keyHead = readHead(),
                      let key = readValue(type: keyHead.type, depth: depth + 1),
                      let valueHead = readHead(),
                      let value = readValue(type: valueHead.type, depth: depth + 1) else { return nil }
                pairs.append((key, value))
            }
            return .map(pairs)
        case 9:
            guard let size = readSize() else { return nil }
            var items: [HuyaTarsValue] = []
            for _ in 0..<size {
                guard let head = readHead(),
                      let value = readValue(type: head.type, depth: depth + 1) else { return nil }
                items.append(value)
            }
            return .list(items)
        case 10:
            guard let fields = readStructFields(depth: depth + 1) else { return nil }
            return .struct(fields)
        case 12:
            return .int(0)
        case 13:
            // Simple list: element head (byte), TARS-int length, bytes.
            guard readHead() != nil, let size = readSize(),
                  let raw = readBytes(count: size) else { return nil }
            return .bytes(Data(raw))
        default:
            return nil
        }
    }
}

private enum HuyaTarsWriter {
    static func writeHead(type: Int, tag: Int, to data: inout Data) {
        if tag < 15 {
            data.append(UInt8((tag << 4) | type))
        } else {
            data.append(UInt8(0xF0 | type))
            data.append(UInt8(tag & 0xFF))
        }
    }

    static func writeInt(_ value: Int64, tag: Int, to data: inout Data) {
        if value == 0 {
            writeHead(type: 12, tag: tag, to: &data)
        } else if value >= -128 && value <= 127 {
            writeHead(type: 0, tag: tag, to: &data)
            appendBigEndian(value, count: 1, to: &data)
        } else if value >= -32768 && value <= 32767 {
            writeHead(type: 1, tag: tag, to: &data)
            appendBigEndian(value, count: 2, to: &data)
        } else if value >= -2147483648 && value <= 2147483647 {
            writeHead(type: 2, tag: tag, to: &data)
            appendBigEndian(value, count: 4, to: &data)
        } else {
            writeHead(type: 3, tag: tag, to: &data)
            appendBigEndian(value, count: 8, to: &data)
        }
    }

    static func writeString(_ value: String, tag: Int, to data: inout Data) {
        let utf8 = [UInt8](value.utf8)
        if utf8.count > 255 {
            writeHead(type: 7, tag: tag, to: &data)
            appendBigEndian(Int64(utf8.count), count: 4, to: &data)
        } else {
            writeHead(type: 6, tag: tag, to: &data)
            data.append(UInt8(utf8.count))
        }
        data.append(contentsOf: utf8)
    }

    static func writeBytes(_ value: Data, tag: Int, to data: inout Data) {
        writeHead(type: 13, tag: tag, to: &data)
        writeHead(type: 0, tag: 0, to: &data) // element type: byte
        writeInt(Int64(value.count), tag: 0, to: &data)
        data.append(value)
    }

    private static func appendBigEndian(_ value: Int64, count: Int, to data: inout Data) {
        var shift = (count - 1) * 8
        while shift >= 0 {
            data.append(UInt8((value >> shift) & 0xFF))
            shift -= 8
        }
    }
}
