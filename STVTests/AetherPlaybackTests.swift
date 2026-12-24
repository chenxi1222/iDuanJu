import XCTest
@testable import STV

/// MPVPlayerEngine really decodes through each input path the coordinator uses.
@MainActor
final class MPVPlaybackTests: XCTestCase {
    private func playFor(_ src: PlaybackCoordinator.Source, seconds want: Double = 1.5, timeout: TimeInterval = 40) async throws -> (Double, String) {
        let e = try MPVPlayerEngine()
        defer { e.stop() }
        try await e.load(src, stream: nil, start: nil, title: "test")
        e.muted = true
        e.play(rate: 1)
        let deadline = Date().addingTimeInterval(timeout)
        while e.currentTime < want, Date() < deadline { try await Task.sleep(for: .milliseconds(250)) }
        return (e.currentTime, e.routeLabel)
    }

    func testLiveFLVURLDetectionForDouyuCDNVariants() throws {
        let urls = [
            "https://hls-douyucdn.example/live/room123?wsSecret=abc",
            "https://stream.douyucdn2.cn/live/room123.flv?token=abc",
            "rtmp://live.example.com/live/room123",
            "https://cdn.example.com/live/room123.flv?token=abc"
        ]
        for value in urls {
            XCTAssertTrue(MPVPlayerEngine.isLiveFLVURL(try XCTUnwrap(URL(string: value))), value)
        }
    }

    func testLiveFLVURLDetectionDoesNotMisclassifyHLSOrMP4() throws {
        let urls = [
            "https://stream.douyucdn2.cn/live/room123.m3u8?token=abc",
            "https://cdn.example.com/video/episode.mp4",
            "https://cdn.example.com/live/room123.mpd"
        ]
        for value in urls {
            XCTAssertFalse(MPVPlayerEngine.isLiveFLVURL(try XCTUnwrap(URL(string: value))), value)
        }
    }

    /// Local file (红果 episodes after CENC decryption land here).
    func testFixtureFilePlays() async throws {
        let data = try TDLibStreamTests.fixture("player_landscape.mp4")
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("mpv_fixture.mp4")
        try data.write(to: u)
        let (t, route) = try await playFor(.file(u), seconds: 1.0)
        print("MPV file: \(route) t=\(t)")
        XCTAssertGreaterThanOrEqual(t, 1.0)
    }

    /// TDLib streaming: MPV reads through LocalHLSProxy `/tg/` loopback HTTP stream.
    func testTDLibProxyPlays() async throws {
        let data = try TDLibStreamTests.fixture("player_landscape.mp4")
        let src = MockTDFileSource(data, block: 16_384)
        let s = try XCTUnwrap(LocalHLSProxy.shared.tdURL(TDFileRef(id: 4242, size: data.count), budget: 4 * 1_048_576, source: src, chunk: 65_536))
        defer { if let t = LocalHLSProxy.token(of: s) { LocalHLSProxy.shared.release(t) } }
        let u = try XCTUnwrap(URL(string: s))
        guard case .url? = MPVPlayerEngine.input(for: .direct(u)) else { return XCTFail("TD route not mapped") }
        let (t, route) = try await playFor(.direct(u), seconds: 1.0)
        print("MPV td: \(route) t=\(t) windows=\(src.requests.count)")
        XCTAssertGreaterThanOrEqual(t, 1.0)
        XCTAssertFalse(src.requests.isEmpty)
    }

    /// Network: keyless HLS goes through the loopback proxy playlist (ad-strip applies) and plays.
    func testLiveHLSThroughAdStripProxy() async throws {
        let master = "https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_ts/master.m3u8"
        guard (try? await URLSession.shared.data(from: URL(string: master)!)) != nil else { throw XCTSkip("network unavailable") }
        let p = try XCTUnwrap(LocalHLSProxy.shared.playlistURL(master, headers: [:], strip: false, budget: 0))
        defer { if let t = LocalHLSProxy.token(of: p) { LocalHLSProxy.shared.release(t) } }
        let (t, route) = try await playFor(.direct(URL(string: p)!), seconds: 2)
        print("AETHER hls: \(route) t=\(t)")
        XCTAssertGreaterThanOrEqual(t, 2)
    }

    /// Network: progressive MP4 with custom headers straight from the CDN.
    func testLiveRemoteMP4WithHeaders() async throws {
        let mp4 = URL(string: "https://devstreaming-cdn.apple.com/videos/wwdc/2016/102w0bsn0ge83qfv7za/102/102_sd_platforms_state_of_the_union.mp4")!
        guard (try? await URLSession.shared.data(for: { var r = URLRequest(url: mp4); r.httpMethod = "HEAD"; return r }())) != nil else { throw XCTSkip("network unavailable") }
        let (t, route) = try await playFor(.remote(mp4, ["Referer": "https://developer.apple.com/"]), seconds: 2)
        print("AETHER remote: \(route) t=\(t)")
        XCTAssertGreaterThanOrEqual(t, 2)
    }

    func testResizeDoesNotSeekOrBuffer() async throws {
        let data = try TDLibStreamTests.fixture("player_landscape.mp4")
        let src = MockTDFileSource(data, block: 16_384)
        let s = try XCTUnwrap(LocalHLSProxy.shared.tdURL(TDFileRef(id: 4245, size: data.count), budget: 4 * 1_048_576, source: src, chunk: 65_536))
        defer { if let t = LocalHLSProxy.token(of: s) { LocalHLSProxy.shared.release(t) } }
        let u = try XCTUnwrap(URL(string: s))

        let e = try MPVPlayerEngine()
        defer { e.stop() }
        let win = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        win.isHidden = false
        e.surface.frame = win.bounds
        win.addSubview(e.surface)
        e.surface.setNeedsLayout()
        e.surface.layoutIfNeeded()

        try await e.load(.direct(u), stream: nil, start: nil, title: "resize-regression")
        e.muted = true
        e.play(rate: 1)

        let startDeadline = Date().addingTimeInterval(15)
        while (!e.hasRenderedFrame || e.isWaiting) && Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(e.hasRenderedFrame)
        let seeksBefore = e.debugSeekCount
        let cacheBefore = e.debugPausedForCacheTransitions

        // Simulate portrait -> landscape rotation.
        win.frame = CGRect(x: 0, y: 0, width: 852, height: 393)
        e.surface.frame = win.bounds
        e.surface.setNeedsLayout()
        e.surface.layoutIfNeeded()

        var waitingSamples = 0
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(15))
            if e.isWaiting { waitingSamples += 1 }
        }
        XCTAssertGreaterThan(e.debugOutputSize.width, e.debugOutputSize.height)
        XCTAssertEqual(e.debugSeekCount, seeksBefore)
        XCTAssertEqual(e.debugPausedForCacheTransitions, cacheBefore)
        XCTAssertEqual(waitingSamples, 0)
    }

    /// Regression for #87: entering background sets `vid="no"` to detach Metal; calling `stop()` and loading
    /// another episode must restore `vid="auto"` so subsequent playback never stays permanently black.
    func testBackgroundAndStopNeverLeavesVideoTrackDisabled() async throws {
        let data = try TDLibStreamTests.fixture("player_landscape.mp4")
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("mpv_bg_stop_\(UUID().uuidString).mp4")
        try data.write(to: u)
        defer { try? FileManager.default.removeItem(at: u) }

        let e = try MPVPlayerEngine()
        defer { e.stop() }
        let win = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        win.isHidden = false
        e.surface.frame = win.bounds
        win.addSubview(e.surface)
        e.surface.setNeedsLayout()
        e.surface.layoutIfNeeded()

        try await e.load(.file(u), stream: nil, start: nil, title: "before-bg")
        e.muted = true
        e.play(rate: 1)
        let firstDeadline = Date().addingTimeInterval(10)
        while (!e.hasRenderedFrame || e.presentationSize.width <= 0) && Date() < firstDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(e.hasRenderedFrame)
        XCTAssertGreaterThan(e.presentationSize.width, 0)

        // Trigger background VO teardown (`vid = "no"`), then stop without a foreground restore first.
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        e.stop()

        // Reload and play: video track must be active again and surface must report healthy.
        try await e.load(.file(u), stream: nil, start: nil, title: "after-bg-stop")
        e.muted = true
        e.play(rate: 1)
        let secondDeadline = Date().addingTimeInterval(10)
        while (!e.hasRenderedFrame || e.presentationSize.width <= 0 || e.currentTime < 0.4) && Date() < secondDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(e.hasRenderedFrame, "MPV must render video frames again after background + stop + reload")
        XCTAssertGreaterThan(e.presentationSize.width, 0, "Video dimensions must be restored after background + stop")
        XCTAssertTrue(e.isVideoSurfaceHealthy, "Video surface must report healthy after recovery")
        XCTAssertGreaterThanOrEqual(e.currentTime, 0.4)
    }
}
