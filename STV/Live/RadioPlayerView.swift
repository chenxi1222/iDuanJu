import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer
import AVKit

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
    /// 睡眠定时（分钟），nil 为关闭；到点自动暂停。
    @Published var sleepMinutes: Int?
    @Published var sleepDeadline: Date?
    private var sleepTask: Task<Void, Never>?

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

    /// 是否有正在播放（或已暂停/加载中）的电台，供电台页右上角
    /// 图标判断能否点回正在播放页。
    var hasNowPlaying: Bool { station != nil && player.currentItem != nil }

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

    /// 列表模式点台：切到指定台并开播。
    func play(at newIndex: Int) {
        guard stations.indices.contains(newIndex) else { return }
        if newIndex == index && player.currentItem != nil {
            if !isPlaying { toggle() }
            return
        }
        index = newIndex
        loadCurrent()
    }

    /// 睡眠定时：播客式选项，到点暂停（不切台，醒来可继续播）。
    func setSleep(minutes: Int?) {
        sleepTask?.cancel()
        sleepMinutes = minutes
        guard let minutes, minutes > 0 else {
            sleepDeadline = nil
            return
        }
        let deadline = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepDeadline = deadline
        sleepTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            if self.isPlaying { self.toggle() }
            self.sleepMinutes = nil
            self.sleepDeadline = nil
        }
    }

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
    @State private var showStationList = false
    /// 从列表点台进入时自动开播；从电台页图标返回正在播放时
    /// 不重新加载、不打断当前播放（暂停状态也保持）。
    private let autoStart: Bool

    init(stations: [LiveRoomItem], startIndex: Int) {
        let shared = RadioPlayerModel.shared
        shared.configure(stations: stations, startIndex: startIndex)
        _model = StateObject(wrappedValue: shared)
        autoStart = true
    }

    /// 返回正在播放的电台：沿用单例现有的台单与位置，不 configure，
    /// 避免当前列表与正在播放的台不一致时被切台。
    init(resumingNowPlaying: Bool) {
        _model = StateObject(wrappedValue: RadioPlayerModel.shared)
        autoStart = false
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
                // 播放控制行：睡眠定时放播客位置（控制行最右）。
                ZStack {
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
                    HStack {
                        Spacer()
                        sleepMenu
                    }
                }
                // 音量条（仿 Apple 播客粗滑杆）：控制按钮下方，MPVolumeView
                // 直接调系统音量，硬件按键/控制中心改动自动同步。
                RadioSystemVolumeBar()
                    .padding(.horizontal, 12)
                // 底部右边：AirPlay 投放 + 列表模式。
                HStack(spacing: 28) {
                    Spacer()
                    RadioAirPlayButton()
                        .frame(width: 44, height: 44)
                    Button { showStationList = true } label: {
                        Image(systemName: "list.bullet")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("电台列表")
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { if autoStart { model.start() } }
        .sheet(isPresented: $showStationList) {
            RadioStationListView(model: model)
        }
        // 退出页面不停止：后台继续播放，锁屏/控制中心可暂停切台。
    }
}


extension RadioPlayerView {
    /// 睡眠定时菜单（播客式）：关闭/5/10/15/30/45/60/90 分钟，到点暂停。
    fileprivate var sleepMenu: some View {
        Menu {
            Button {
                model.setSleep(minutes: nil)
            } label: {
                if model.sleepMinutes == nil {
                    Label("关闭", systemImage: "checkmark")
                } else {
                    Text("关闭")
                }
            }
            ForEach([5, 10, 15, 30, 45, 60, 90], id: \.self) { minutes in
                Button {
                    model.setSleep(minutes: minutes)
                } label: {
                    if model.sleepMinutes == minutes {
                        Label("\(minutes) 分钟后暂停", systemImage: "checkmark")
                    } else {
                        Text("\(minutes) 分钟后暂停")
                    }
                }
            }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: model.sleepMinutes == nil ? "moon.zzz" : "moon.zzz.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(model.sleepMinutes == nil ? .white.opacity(0.85) : STVTheme.accent)
                if let deadline = model.sleepDeadline {
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        let remain = max(0, Int(deadline.timeIntervalSinceNow / 60) + 1)
                        Text("\(remain)分")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(STVTheme.accent)
                    }
                }
            }
            .frame(width: 52, height: 52)
        }
        .accessibilityLabel("睡眠定时")
    }
}

/// AirPlay 投放按钮（播客底部中间图标的功能）：选耳机/音箱输出。
private struct RadioAirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = UIColor.white.withAlphaComponent(0.85)
        view.activeTintColor = UIColor(STVTheme.accent)
        view.prioritizesVideoDevices = false
        view.accessibilityLabel = "AirPlay 投放"
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// 列表模式：当前台单（队列），点台切换播放，正在播放高亮。
private struct RadioStationListView: View {
    @ObservedObject var model: RadioPlayerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(model.stations.enumerated()), id: \.element.id) { offset, station in
                    Button {
                        model.play(at: offset)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            let cover = station.cover.isEmpty ? station.avatar : station.cover
                            if cover.isEmpty {
                                Image(systemName: "radio")
                                    .frame(width: 48, height: 48)
                                    .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            } else {
                                CoverView(url: cover, corner: 10, maxPixelSize: CoverPixels.thumb)
                                    .frame(width: 48, height: 48)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(station.title.isEmpty ? station.anchor : station.title)
                                    .font(.system(size: 16, weight: offset == model.index ? .bold : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(station.category)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if offset == model.index {
                                Image(systemName: model.isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                                    .foregroundStyle(STVTheme.accent)
                            }
                        }
                    }
                }
            }
            .navigationTitle("电台列表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// 系统音量条（仿 Apple 播客粗滑杆）：控制按钮下方，粗胶囊滑杆
/// 两端内嵌喇叭图标；底层 MPVolumeView 直接调系统音量，硬件按键
/// 与控制中心同步回显。音乐模块同款随 Music/** 排除编译，故自带。
private struct RadioSystemVolumeBar: View {
    var body: some View {
        ZStack {
            #if targetEnvironment(simulator)
            // 模拟器 MPVolumeView 滑杆不可用，给静态粗胶囊占位。
            Capsule().fill(.white.opacity(0.35))
                .overlay(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.95))
                        .frame(width: 160)
                }
                .frame(height: 28)
            #else
            VolumeBridge()
                .frame(maxWidth: .infinity)
                .frame(height: 36)
            #endif
            HStack {
                Image(systemName: "speaker.fill")
                Spacer()
                Image(systemName: "speaker.wave.3.fill")
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.black.opacity(0.55))
            .padding(.horizontal, 14)
            .allowsHitTesting(false)
        }
        .frame(height: 36)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("系统音量")
    }

    private struct VolumeBridge: UIViewRepresentable {
        func makeUIView(context: Context) -> CompactVolumeView { CompactVolumeView() }
        func updateUIView(_ uiView: CompactVolumeView, context: Context) {}
        @available(iOS 16.0, *)
        func sizeThatFits(_ proposal: ProposedViewSize, uiView: CompactVolumeView, context: Context) -> CGSize? {
            CGSize(width: proposal.width ?? 260, height: min(proposal.height ?? 36, 36))
        }
    }

    private final class CompactVolumeView: MPVolumeView {
        init() {
            super.init(frame: CGRect(x: 0, y: 0, width: 260, height: 36))
            backgroundColor = .clear
            showsRouteButton = false
            showsVolumeSlider = true
            // 粗胶囊：已填充近白、未填充半透白，无滑块圆点（仿播客）。
            let minImg = Self.capsule(height: 28, color: UIColor.white.withAlphaComponent(0.95))
            let maxImg = Self.capsule(height: 28, color: UIColor.white.withAlphaComponent(0.35))
            for st: UIControl.State in [.normal, .highlighted, .disabled] {
                setMinimumVolumeSliderImage(minImg, for: st)
                setMaximumVolumeSliderImage(maxImg, for: st)
                setVolumeThumbImage(UIImage(), for: st)
            }
            subviews.compactMap { $0 as? UISlider }.first?.accessibilityLabel = "系统音量"
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func volumeSliderRect(forBounds bounds: CGRect) -> CGRect { bounds }

        private static func capsule(height: CGFloat, color: UIColor) -> UIImage {
            let sz = CGSize(width: height * 2 + 1, height: height)
            return UIGraphicsImageRenderer(size: sz).image { _ in
                color.setFill()
                UIBezierPath(roundedRect: CGRect(origin: .zero, size: sz), cornerRadius: height * 0.5).fill()
            }.resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: height, bottom: 0, right: height))
        }
    }
}
