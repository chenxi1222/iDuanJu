import Foundation

/// Real-time platform danmaku （斗鱼/虎牙）, ported from
/// Simple Live `simple_live_core` danmaku implementations. Messages are
/// fed into the existing DanmakuOverlay as time-coded comments stamped
/// with the current playback time, so the VOD danmaku layer, settings
/// and on/off toggle are reused unchanged.

struct LiveDanmakuMessage {
    let text: String
    /// `#RRGGBB`
    let colorHex: String
    let user: String
}

/// Handle for a running danmaku WebSocket connection.
final class LiveDanmakuConnection {
    private let onCancel: () -> Void
    private var cancelled = false
    private let lock = NSLock()

    init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }

    func cancel() {
        lock.lock()
        let first = !cancelled
        cancelled = true
        lock.unlock()
        if first { onCancel() }
    }
}

enum LiveDanmaku {
    /// Starts receiving danmaku for a platform room. `onMessage` is called
    /// on an arbitrary queue; `onStatus` reports connection state in plain
    /// language for the danmaku settings status line.
    static func start(platform: LivePlatformKind, roomId: String,
                      onMessage: @escaping (LiveDanmakuMessage) -> Void,
                      onStatus: @escaping (String) -> Void) -> LiveDanmakuConnection {
        switch platform {
        case .douyu: return DouyuDanmaku.start(roomId: roomId, onMessage: onMessage, onStatus: onStatus)
        case .huya: return HuyaDanmaku.start(roomId: roomId, onMessage: onMessage, onStatus: onStatus)
        case .kuaishou: return KuaishouDanmaku.start(roomId: roomId, onMessage: onMessage, onStatus: onStatus)
        case .bilibili: return BilibiliDanmaku.start(roomId: roomId, onMessage: onMessage, onStatus: onStatus)
        case .douyin:
            // 抖音暂无弹幕（参考实现也没有现成路径）。
            onStatus("抖音暂不支持弹幕")
            return LiveDanmakuConnection {}
        }
    }
}
