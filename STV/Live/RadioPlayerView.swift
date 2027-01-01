import SwiftUI
import AVFoundation
import MediaPlayer

/// 电台专用播放页：借原版音乐模块的播放能力（AVPlayer 纯音频直连 +
/// 后台播放 + 锁屏控制），不恢复独立音乐栏。直播视频播放器
/// （PlaybackCoordinator + 本地 HLS 代理 + MPV 回退）对纯音频 HLS
/// 会报 -11833 无法解码，故电台不走那条链：插件 streams 直连
/// AVURLAsset（带 UA 头），Info.plist 已有 audio 后台模式。
@MainActor
final class RadioPlayerModel: ObservableObject {
    @Published var index: Int
    @Published var isPlaying = false
    @Published var isLoading = false
    @Published var errorText: String?

    static let shared = RadioPlayerModel(stations: [], startIndex: 0)
    private(set) var stations: [LiveRoomItem]
    private let player = AVPlayer()
    private var statusObserver: NSKeyValueObservation?
    private var loadTask: Task<Void, Never>?

    init(stations: [LiveRoomItem], startIndex: Int) {
        self.stations = stations
        self.index = min(max(startIndex, 0), max(stations.count - 1, 0))
    }

    var station: LiveRoomItem? { stations.indices.contains(index) ? stations[index] : nil }

    private var remoteRegistered = false
    func configure(stations: [LiveRoomItem], startIndex: Int) {
        let targetId = stations.indices.contains(startIndex) ? stations[startIndex].roomId : nil
        let sameStation = self.station?.roomId != nil && self.station?.roomId == targetId
        self.stations = stations
        if !sameStation || player.currentItem == nil {
            index = min(max(startIndex, 0), max(stations.count - 1, 0))
        }
    }

    func start() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        if !remoteRegistered { registerRemoteCommands(); remoteRegistered = true }
        if player.currentItem == nil || !isPlaying { loadCurrent() }
    }

    func stop() {
        loadTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func toggle() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else if player.currentItem != nil {
            player.play()
            isPlaying = true
        } else {
            loadCurrent()
        }
        updateNowPlaying()
    }

    func step(_ delta: Int) {
        guard !stations.isEmpty else { return }
        index = (index + delta + stations.count) % stations.count
        loadCurrent()
    }

    func retry() { loadCurrent() }

    private func loadCurrent() {
        guard let station else { return }
        loadTask?.cancel()
        isLoading = true
        errorText = nil
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stream = try await LivePluginBridge.playStream(platform: .radio, roomId: station.roomId)
                guard !Task.isCancelled else { return }
                let asset = AVURLAsset(url: stream.url, options: [
                    "AVURLAssetHTTPHeaderFieldsKey": stream.headers
                ])
                let item = AVPlayerItem(asset: asset)
                statusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                    Task { @MainActor in
                        guard let self else { return }
                        if item.status == .readyToPlay {
                            self.isLoading = false
                        } else if item.status == .failed {
                            self.isLoading = false
                            self.isPlaying = false
                            self.errorText = item.error?.localizedDescription ?? "播放失败，请重试"
                        }
                    }
                }
                player.replaceCurrentItem(with: item)
                player.play()
                isPlaying = true
                updateNowPlaying()
            } catch {
                guard !Task.isCancelled else { return }
                isLoading = false
                isPlaying = false
                errorText = (error as? LivePlatformError)?.message ?? error.localizedDescription
            }
        }
    }

    private func updateNowPlaying() {
        guard let station else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: station.title.isEmpty ? station.anchor : station.title,
            MPMediaItemPropertyArtist: station.category,
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        let cover = station.cover.isEmpty ? station.avatar : station.cover
        if let url = URL(string: cover), !cover.isEmpty {
            Task.detached {
                if let (data, _) = try? await URLSession.shared.data(from: url),
                   let image = UIImage(data: data) {
                    let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                    await MainActor.run {
                        info[MPMediaItemPropertyArtwork] = artwork
                        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
                    }
                }
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func registerRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.isPlaying == false { self?.toggle() } }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.isPlaying == true { self?.toggle() } }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.step(1) }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.step(-1) }
            return .success
        }
    }
}

struct RadioPlayerView: View {
    @StateObject private var model: RadioPlayerModel
    @Environment(\.dismiss) private var dismiss

    init(stations: [LiveRoomItem], startIndex: Int) {
        let shared = RadioPlayerModel.shared
        shared.configure(stations: stations, startIndex: startIndex)
        _model = StateObject(wrappedValue: shared)
    }

    var body: some View {
        let station = model.station
        let cover = station.map { $0.cover.isEmpty ? $0.avatar : $0.cover } ?? ""
        ZStack {
            Color.black.ignoresSafeArea()
            if !cover.isEmpty {
                CoverView(url: cover, corner: 0, maxPixelSize: CoverPixels.wide)
                    .ignoresSafeArea()
                    .blur(radius: 60)
                    .opacity(0.45)
            }
            VStack(spacing: 22) {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.white.opacity(0.14), in: Circle())
                    }
                    Spacer()
                    Text("电台").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
                    Spacer()
                    Color.clear.frame(width: 44, height: 44)
                }
                Spacer()
                Group {
                    if cover.isEmpty {
                        Image(systemName: "radio")
                            .font(.system(size: 72))
                            .foregroundStyle(.white.opacity(0.7))
                            .frame(width: 280, height: 280)
                            .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    } else {
                        CoverView(url: cover, corner: 24, maxPixelSize: CoverPixels.wide)
                            .frame(width: 280, height: 280)
                            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                            .shadow(color: .black.opacity(0.45), radius: 28, y: 14)
                    }
                }
                VStack(spacing: 6) {
                    Text(station.map { $0.title.isEmpty ? $0.anchor : $0.title } ?? "")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Text(model.isLoading ? "正在连接…" : (model.isPlaying ? "正在收听" : (station?.category ?? "")))
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.65))
                    if let errorText = model.errorText {
                        Text(errorText)
                            .font(.system(size: 14))
                            .foregroundStyle(.red.opacity(0.9))
                            .multilineTextAlignment(.center)
                        Button("重试") { model.retry() }
                            .font(.system(size: 15, weight: .semibold))
                            .padding(.horizontal, 22).padding(.vertical, 9)
                            .background(STVTheme.accent, in: Capsule())
                            .foregroundStyle(.black)
                    }
                }
                .padding(.horizontal, 28)
                HStack(spacing: 44) {
                    Button { model.step(-1) } label: {
                        Image(systemName: "backward.fill").font(.system(size: 30)).foregroundStyle(.white)
                    }
                    Button { model.toggle() } label: {
                        ZStack {
                            Circle().fill(.white).frame(width: 76, height: 76)
                            if model.isLoading {
                                ProgressView().tint(.black)
                            } else {
                                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 30, weight: .bold))
                                    .foregroundStyle(.black)
                                    .offset(x: model.isPlaying ? 0 : 2)
                            }
                        }
                    }
                    Button { model.step(1) } label: {
                        Image(systemName: "forward.fill").font(.system(size: 30)).foregroundStyle(.white)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { model.start() }
        // 退出页面不停止：后台继续播放，锁屏/控制中心可暂停切台。
    }
}
