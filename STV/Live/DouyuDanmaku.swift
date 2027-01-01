import Foundation

/// Douyu （斗鱼） live danmaku over WebSocket.
///
/// Ported from Simple Live `simple_live_core`
/// (`lib/src/danmaku/douyu_danmaku.dart`): connects to
/// `wss://danmuproxy.douyu.com:8501`…`:8506`, sends `loginreq` +
/// `joingroup` (gid -9999) in Douyu's STT text format wrapped in the
/// binary frame below, keeps the connection alive with a `mrkl`
/// heartbeat every 45 seconds, and surfaces `chatmsg` entries.
///
/// Binary frame (all integers little-endian):
///   UInt32 length        -- 9 + body byte count (frame size minus 4)
///   UInt32 length again
///   UInt16 type          -- 689 client -> server, 690 server -> client
///   UInt8  encrypted = 0
///   UInt8  reserved  = 0
///   body                 -- STT text, UTF-8
///   UInt8  0             -- trailing terminator
///
/// STT text is `key@=value/key@=value/` with `/` escaped as `@S` and
/// `@` escaped as `@A` inside values. One WebSocket message may carry
/// several frames back to back, so decoding loops over the buffer.
///
/// Verified live against a broadcasting room: `loginres` and real
/// `chatmsg` frames (type 690) arrive after `loginreq`/`joingroup`,
/// and the server answers `mrkl` with its own `mrkl` frame. The
/// server also occasionally sends `pingreq`; like the Dart original
/// it is ignored, the periodic `mrkl` is the keepalive.
///
/// Disconnects reconnect with exponential backoff (3s doubling to a
/// 30s cap, ±20% jitter; reset on open and on any received message),
/// rotating through the six proxy ports, until the returned
/// connection is cancelled.
enum DouyuDanmaku {
    static func start(roomId: String,
                      onMessage: @escaping (LiveDanmakuMessage) -> Void,
                      onStatus: @escaping (String) -> Void) -> LiveDanmakuConnection {
        let trimmed = roomId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onStatus("斗鱼房间号为空")
            return LiveDanmakuConnection(onCancel: {})
        }
        let client = DouyuDanmakuClient(roomId: trimmed, onMessage: onMessage, onStatus: onStatus)
        client.start()
        return LiveDanmakuConnection(onCancel: { client.cancel() })
    }
}

/// One running Douyu danmaku connection. All mutable state is confined
/// to `queue`; user callbacks are delivered on a separate serial queue
/// so a slow consumer cannot stall heartbeats or reconnects, and so
/// calling `cancel()` from inside a callback cannot deadlock.
private final class DouyuDanmakuClient: NSObject, URLSessionWebSocketDelegate {
    private let roomId: String
    private let onMessage: (LiveDanmakuMessage) -> Void
    private let onStatus: (String) -> Void

    private let queue = DispatchQueue(label: "stv.live.douyu-danmaku")
    private let callbackQueue = DispatchQueue(label: "stv.live.douyu-danmaku.callbacks")

    // Everything below is only touched on `queue`.
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var heartbeatTimer: DispatchSourceTimer?
    private var reconnectWorkItem: DispatchWorkItem?
    private var cancelled = false
    private var reconnectPending = false
    private var generation = 0
    private var portOrder = DouyuDanmakuClient.ports.shuffled()
    private var portIndex = 0
    private var opened = false
    /// Consecutive failed/disconnected attempts since the last open or
    /// received message; drives the exponential reconnect backoff.
    private var reconnectAttempt = 0

    private static let ports = [8501, 8502, 8503, 8504, 8505, 8506]
    private static let heartbeatInterval: TimeInterval = 45
    private static let baseReconnectDelay: TimeInterval = 3
    private static let maxReconnectDelay: TimeInterval = 30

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
        // June6699 fork shuffles candidate servers; do the same so a bad
        // proxy port is not always tried first.
        if portIndex >= portOrder.count { portOrder = DouyuDanmakuClient.ports.shuffled(); portIndex = 0 }
        let port = portOrder[portIndex]
        portIndex += 1
        opened = false
        guard let url = URL(string: "wss://danmuproxy.douyu.com:\(port)") else {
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
        guard let session = session else {
            scheduleReconnect(generation: gen)
            return
        }
        reportStatus("正在连接斗鱼弹幕")
        let newTask = session.webSocketTask(with: url)
        task = newTask
        newTask.resume()
        receiveLoop(task: newTask, generation: gen)
        // Per-candidate connect timeout (fork uses 3s): if the socket has
        // not opened in 5s, abandon this port and try the next one instead
        // of waiting out the 15s request timeout with no danmaku.
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self = self, !self.cancelled, gen == self.generation, !self.opened else { return }
            self.scheduleReconnect(generation: gen)
        }
    }

    /// 3s → 6s → 12s → 24s → 30s cap, with ±20% jitter so many
    /// clients (or rooms) do not retry in lockstep after an outage.
    private func nextReconnectDelay() -> TimeInterval {
        let exponent = Double(min(reconnectAttempt, 4))
        let base = min(DouyuDanmakuClient.maxReconnectDelay,
                       DouyuDanmakuClient.baseReconnectDelay * pow(2, exponent))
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
        reportStatus("斗鱼弹幕已断开，\(max(1, Int(delay.rounded()))) 秒后重连")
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
                    switch message {
                    case .data(let data):
                        self.handle(data: data)
                    case .string(let text):
                        self.handle(stt: text)
                    @unknown default:
                        break
                    }
                    self.receiveLoop(task: task, generation: gen)
                case .failure:
                    self.scheduleReconnect(generation: gen)
                }
            }
        }
    }

    private func send(stt: String, generation gen: Int) {
        guard let task = task else { return }
        task.send(.data(DouyuDanmakuClient.encodeFrame(body: stt))) { [weak self] error in
            guard let self = self, error != nil else { return }
            self.queue.async {
                self.scheduleReconnect(generation: gen)
            }
        }
    }

    private func startHeartbeat(generation gen: Int) {
        stopHeartbeat()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + DouyuDanmakuClient.heartbeatInterval,
                       repeating: DouyuDanmakuClient.heartbeatInterval)
        timer.setEventHandler { [weak self] in
            guard let self = self, !self.cancelled, gen == self.generation else { return }
            self.send(stt: "type@=mrkl/", generation: gen)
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
            guard let self = self, !self.cancelled, webSocketTask === self.task else { return }
            self.opened = true
            self.reconnectAttempt = 0
            let gen = self.generation
            let room = DouyuDanmakuClient.escapeSTT(self.roomId)
            self.send(stt: "type@=loginreq/roomid@=\(room)/", generation: gen)
            self.send(stt: "type@=joingroup/rid@=\(room)/gid@=-9999/", generation: gen)
            self.startHeartbeat(generation: gen)
            self.reportStatus("斗鱼弹幕已连接")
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

    // MARK: - Frame codec

    private static func encodeFrame(body: String) -> Data {
        let bodyBytes = [UInt8](body.utf8)
        let length = UInt32(9 + bodyBytes.count)
        var data = Data()
        data.reserveCapacity(13 + bodyBytes.count)
        appendLittleEndian(length, to: &data)
        appendLittleEndian(length, to: &data)
        appendLittleEndian(UInt16(689), to: &data) // client -> server
        data.append(0) // encrypted
        data.append(0) // reserved
        data.append(contentsOf: bodyBytes)
        data.append(0) // trailing terminator
        return data
    }

    private static func appendLittleEndian(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func appendLittleEndian(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    /// Splits a WebSocket payload into its Douyu frames (there may be
    /// several) and handles each STT body. Malformed or truncated
    /// trailing bytes are dropped, matching the Dart original's
    /// swallow-and-continue error handling.
    private func handle(data: Data) {
        let bytes = [UInt8](data)
        var offset = 0
        while offset + 12 <= bytes.count {
            let length = Int(readLittleEndianUInt32(bytes, at: offset))
            guard length >= 9 else { return }
            let frameSize = 4 + length
            guard offset + frameSize <= bytes.count else { return }
            // bytes[offset + 8 ..< offset + 10] is the frame type
            // (690 from the server); bytes[offset + 10] and
            // bytes[offset + 11] are the encrypted/reserved flags.
            let bodyStart = offset + 12
            let bodyEnd = bodyStart + (length - 9)
            let body = String(decoding: bytes[bodyStart..<bodyEnd], as: UTF8.self)
            handle(stt: body)
            offset += frameSize
        }
    }

    private func readLittleEndianUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    // MARK: - STT parsing

    private func handle(stt: String) {
        let fields = DouyuDanmakuClient.parseSTT(stt)
        guard fields["type"] == "chatmsg" else { return }
        // The Dart original drops chat messages without a `dms` field
        // (spam / "阴间弹幕" filtering); keep that behavior.
        guard fields["dms"] != nil else { return }
        guard let text = fields["txt"], !text.isEmpty else { return }
        let user = fields["nn"] ?? ""
        let col = Int(fields["col"] ?? "") ?? 0
        let message = LiveDanmakuMessage(text: text,
                                         colorHex: DouyuDanmakuClient.colorHex(col: col),
                                         user: user)
        let onMessage = self.onMessage
        callbackQueue.async { onMessage(message) }
    }

    /// Parses a flat STT string into key/value pairs. Nested STT
    /// values (which the Dart original expands recursively) are left
    /// as raw strings; `chatmsg` fields are all flat.
    private static func parseSTT(_ stt: String) -> [String: String] {
        var fields: [String: String] = [:]
        for field in stt.split(separator: "/", omittingEmptySubsequences: true) {
            guard let separator = field.range(of: "@=") else { continue }
            let key = String(field[field.startIndex..<separator.lowerBound])
            let rawValue = String(field[separator.upperBound..<field.endIndex])
            fields[key] = unescapeSTT(rawValue)
        }
        return fields
    }

    private static func unescapeSTT(_ value: String) -> String {
        return value
            .replacingOccurrences(of: "@S", with: "/")
            .replacingOccurrences(of: "@A", with: "@")
    }

    private static func escapeSTT(_ value: String) -> String {
        return value
            .replacingOccurrences(of: "@", with: "@A")
            .replacingOccurrences(of: "/", with: "@S")
    }

    /// Douyu `col` color codes, same mapping as the Dart original.
    private static func colorHex(col: Int) -> String {
        switch col {
        case 1: return "#FF0000"
        case 2: return "#1E87F0"
        case 3: return "#7AC84B"
        case 4: return "#FF7F00"
        case 5: return "#9B39F4"
        case 6: return "#FF69B4"
        default: return "#FFFFFF"
        }
    }
}
