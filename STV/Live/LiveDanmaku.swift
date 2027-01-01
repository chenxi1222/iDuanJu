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
        case .huya: return HuyaDanmaku.start(roomId: roomId, onMessage: onMessage, onStatus: onStatus)
        case .kuaishou: return KuaishouDanmaku.start(roomId: roomId, onMessage: onMessage, onStatus: onStatus)
        case .bilibili: return BilibiliDanmaku.start(roomId: roomId, onMessage: onMessage, onStatus: onStatus)
        case .douyu: return DouyuDanmaku.start(roomId: roomId, onMessage: onMessage, onStatus: onStatus)
        case .douyin, .twitch, .soop, .radio:
            // 3903 新增平台暂无原生弹幕协议：置空返回空连接，
            // 只给状态提示，不报错、不影响播放。
            onStatus("\(platform.title)暂不支持弹幕")
            return LiveDanmakuConnection {}
        }
    }
}
