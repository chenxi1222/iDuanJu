import AVFoundation
import AVKit
import MediaPlayer
import Combine
import UIKit

@MainActor
extension PlaybackCoordinator {
    // MARK: Controls

    func togglePause() {
        // Interrupted: playback is already stopped whatever the button shows, so this tap means ▶.
        let failed = current.flatMap { errors[$0] } != nil
        setPaused(failed || interrupted || (readyIndex != nil && engine.isPaused && !engine.isWaiting) ? false : wantsPlayback)
    }

    func setPaused(_ value: Bool) {
        pausedByBackground = false
        let wasInterrupted = interrupted
        if !value {
            interrupted = false
            if wasInterrupted { recoverInterruptedTransport = true; audioSessionActive = false }
        } else { recoverInterruptedTransport = false }
        wantsPlayback = !value
        transportPaused = value
        splitBrainPlayTicks = 0
        if value {
            lastExplicitPauseAt = CACurrentMediaTime()
            pipRestoreGraceUntil = .distantPast
            continuePiP = false
        } else {
            lastExplicitPauseAt = 0
        }
        if value {
            engine.pause()
            setPrefetchPaused(true)
            save(force: true)
        } else if readyIndex != nil {
            startTimer()
            // An explicit play wins over a stale interruption: iOS does not promise an `.ended` (another app's
            // audio, PiP interrupted by another app), and waiting for it left ▶ dead until the player was reopened.
            if !isLive, duration > 0, engine.currentTime >= duration - 0.15, engine.kind == .avplayer { seek(fraction: 0) }
            play()
        } else if let current, errors[current] != nil {
            startTimer()
            retry(current)
        }
        publishNowPlaying()
    }

    func play() {
        startTimer()
        setPrefetchPaused(false)
        activateAudioSession()
        lastExplicitPauseAt = 0
        splitBrainPlayTicks = 0
        if transportPaused { transportPaused = false }
        let rate = effectiveRate
        let recover = recoverInterruptedTransport
        recoverInterruptedTransport = false
        engine.play(rate: rate)
    }

    func bindTransportRequests(_ target: PlayerEngine) {
        target.onPlaybackRequested = { [weak self, weak target] playing in
            guard let self, let target, self.engine === target, !self.restoringPiP else { return }
            if !playing, Date() < self.pipRestoreGraceUntil {
                self.resumeIfRequested()
                return
            }
            guard self.readyIndex != nil else {
                // nothing of the current episode is open yet: what the core holds is the one before
                if playing { target.pause() }
                return
            }
            self.setPaused(!playing)
        }
    }

    func resumeIfRequested() {
        guard wantsPlayback, !interrupted, readyIndex != nil else { return }
        if engine.isPaused {
            play()
        } else {
            startTimer()
            if transportPaused && !engine.isWaiting {
                transportPaused = false
                publishNowPlaying()
            }
        }
    }

    func setMuted(_ on: Bool) {
        muted = on
        engine.muted = on
    }

    /// ±10 s buttons / double tap.
    func seek(by seconds: Double) {
        guard duration > 0, !isLive else { return }
        let base = seekHold?.target ?? engine.currentTime
        let t = max(0, min(duration - 0.5, base + seconds))
        seek(fraction: t / duration)
    }

    func attachExternalSubtitles(for index: Int) {
        externalSubtitles.attach(chosen[index]?.subtitles ?? [], lan: chosen[index]?.lan)
        telemetry.subtitle = nil
        if !externalSubtitlesDisabled,
           engine.selectedSubtitle == nil,
           let preferred = externalSubtitles.preferredTrackID() {
            externalSubtitles.select(preferred) { _ in }
        }
        refreshMediaOptions()
    }

    func refreshMediaOptions() {
        let a = engine.audioTracks, st = engine.subtitleTracks
        if a != audioOptions { audioOptions = a }
        let all = st + externalSubtitles.tracks
        if all != subtitleOptions { subtitleOptions = all }
        if engine.selectedAudio != audioSelected { audioSelected = engine.selectedAudio }
        if externalSubtitles.selected != nil, engine.selectedSubtitle != nil {
            engine.selectSubtitle(nil)
        }
        let sel = externalSubtitles.selected ?? engine.selectedSubtitle
        if sel != subtitleSelected { subtitleSelected = sel }
    }

    /// Track ids are `MediaTrack.id`; nil subtitle = off.
    func selectAudio(_ id: Int) { engine.selectAudio(id); audioSelected = id }
    func selectSubtitle(_ id: Int?) {
        if let id, externalSubtitles.owns(id) {
            externalSubtitlesDisabled = false
            engine.selectSubtitle(nil)
            externalSubtitles.select(id) { [weak self] message in self?.notice = message }
        } else {
            externalSubtitlesDisabled = (id == nil)
            externalSubtitles.select(nil)
            engine.selectSubtitle(id)
            telemetry.subtitle = nil
        }
        subtitleSelected = id
    }

    func seek(fraction: Double) {
        guard duration > 0, !isLive else { return }
        startTimer()
        let now = CACurrentMediaTime()
        let target = max(0, min(duration, duration * fraction))
        clock.update { $0.time = target }
        seekHold = (target, now + 3.0, now + 10.0)
        clockAnchor = (target, now, engine.currentTime)
        enqueueSeek(to: target)
        updatePrefetch(at: target, force: true)
    }

    /// Coalesces rapid scrubber taps so at most one engine seek is in flight at a time, preventing
    /// CoreMedia / AudioUnit audio-renderer drops caused by overlapping cancelled seeks.
    func enqueueSeek(to target: Double) {
        pendingSeekTarget = target
        guard seekTask == nil else { return }
        let token = activation
        let taskID = UUID()
        seekTaskID = taskID
        seekTask = Task { @MainActor [weak self] in
            defer {
                if self?.seekTaskID == taskID {
                    self?.seekTask = nil
                    self?.seekTaskID = nil
                }
            }
            while let self, !Task.isCancelled, self.activation == token, let nextTarget = self.pendingSeekTarget {
                self.pendingSeekTarget = nil
                guard self.readyIndex != nil else { return }
                let eng = self.engine
                await eng.seek(to: nextTarget)
                guard !Task.isCancelled, self.activation == token, self.engine === eng else { return }
                if self.pendingSeekTarget == nil, self.wantsPlayback, !self.interrupted {
                    self.activateAudioSession()
                    eng.muted = self.muted
                    if eng.isPaused && !eng.isWaiting {
                        self.play()
                    }
                }
            }
        }
    }

    /// Follow the playhead (seek restarts prefetch from the new position) and refresh the HUD figure.
    func updatePrefetch(at t: Double, force: Bool = false) {
        guard let i = readyIndex, let tok = prefetchTokens[i] else { return }
        guard force || Date().timeIntervalSince(lastPrefetchPoll) > 1 else { return }
        lastPrefetchPoll = Date()
        // MP4 units are chunk indices; map playback time to a chunk by fraction of the duration.
        let pos: Double
        if chosen[i]?.kind.isProgressiveMP4 == true, duration > 0, let st = LocalHLSProxy.shared.status(tok), st.total >= 0 {
            pos = (t / duration) * Double(LocalHLSProxy.shared.mp4Chunks(tok))
        } else { pos = t }
        LocalHLSProxy.shared.setPosition(tok, pos)
        if let st = LocalHLSProxy.shared.status(tok) {
            let until = chosen[i]?.kind.isProgressiveMP4 == true
                ? min(duration, st.until / Double(max(1, LocalHLSProxy.shared.mp4Chunks(tok))) * duration) : st.until
            setPrebuffer(bytes: st.bytes, until: until, lowStorage: st.lowStorage)
        }
    }

    func setPrebuffer(bytes: Int, until: Double, lowStorage: Bool) {
        clock.update { $0.prebufferedUntil = until }
        // The HUD shows whole megabytes: do not publish every few kilobytes.
        let next = PlaybackTelemetry.Prebuffer(bytes: (bytes >> 20) << 20, until: until.rounded(), lowStorage: lowStorage)
        if next != telemetry.prebuffer { telemetry.prebuffer = next }
    }

    func tick() {
        guard readyIndex != nil else { return }
        let t = engine.currentTime
        guard t.isFinite else { return }
        let d = engine.duration
        let buffered = engine.bufferedUntil
        let waiting = engine.isWaiting
        let inFlightSeek = seekTask != nil || pendingSeekTarget != nil || engine.isSeeking
        var shown = t
        if let hold = seekHold {
            let now = CACurrentMediaTime()
            let settled = !inFlightSeek && !waiting && (abs(t - hold.target) < 1.5 || now > hold.until)
            if settled || now > hold.hardUntil {
                seekHold = nil
            } else {
                shown = hold.target
            }
        }
        clock.update { s in
            s.time = shown
            s.loadedUntil = buffered
            if d.isFinite, d > 0, !isLive, abs(d - s.duration) > 0.01 { s.duration = d }
        }
        let stopped = engine.isPaused && !waiting
        if stopped != transportPaused { transportPaused = stopped }
        if waiting != waitingForMedia { waitingForMedia = waiting }
        // Split-brain guard: if foreground inline playback is continuously advancing frames while
        // coordinator pause flags stayed stuck (e.g. missed audio-interruption `.ended` or PiP restore race),
        // reconcile back to playing after 2 consecutive ticks outside the fresh-pause grace window.
        if !stopped, !waiting, !backgrounded, !pipActive, !restoringPiP,
           current.flatMap({ errors[$0] }) == nil,
           engine.hasRenderedFrame,
           (!wantsPlayback || interrupted),
           CACurrentMediaTime() - lastExplicitPauseAt > 0.8 {
            splitBrainPlayTicks += 1
            if splitBrainPlayTicks >= 2 {
                splitBrainPlayTicks = 0
                interrupted = false
                wantsPlayback = true
                if transportPaused { transportPaused = false }
                publishNowPlaying()
            }
        } else {
            splitBrainPlayTicks = 0
        }
        if stopped && !wantsPlayback && seekHold == nil && seekTask == nil {
            pauseTimer()
            return
        }
        let s = engine.presentationSize
        if s.width > 0, s != videoSize { videoSize = s }
        if !hasFirstFrame, let i = readyIndex, let src = openedSource, engine.droppedVideoTrack {
            if !isLive, t > 0.05 { carryPosition = (i, t) }
            playbackFailed(i, src: src, container: openedContainer, engine: engine.kind, error: AVError(.decoderNotFound), stalled: false)
            return
        }
        if !hasFirstFrame, (!waiting && !stopped && engine.hasRenderedFrame)
            || (!waiting && !stopped && openedContainer == .audio && t > startPosition + 0.15) {
            hasFirstFrame = true
            watchdog?.cancel()
            if let i = readyIndex { attempts[i]?.engines = [] }
        }
        // Mid-playback black-screen watchdog (#87): if audio/clock keeps advancing while the inline video surface
        // lost its compositor or video track, rebuild the surface in-place first, then failover at the same timestamp.
        if hasFirstFrame, !stopped, !waiting, !pipActive, !backgrounded, !restoringPiP, openedContainer != .audio, t > 0.5,
           !engine.isVideoSurfaceHealthy {
            blackScreenSeconds += 0.25
            if !surfaceRecoveryAttempted, blackScreenSeconds >= 1.5 {
                surfaceRecoveryAttempted = true
                engine.recoverVideoSurface()
            } else if blackScreenSeconds >= 3.5, let i = readyIndex, let src = openedSource {
                blackScreenSeconds = 0
                surfaceRecoveryAttempted = false
                if !isLive { carryPosition = (i, t) }
                if canTryOtherEngine(i, src, openedContainer) || PlayerEngineSettings.isLocked() {
                    playbackFailed(i, src: src, container: openedContainer, engine: engine.kind, error: AVError(.decoderNotFound), stalled: false)
                } else {
                    var a = attempts[i] ?? Attempts()
                    a.failures += 1
                    attempts[i] = a
                    if a.failures <= Self.maxFailures {
                        save(force: true)
                        engine.stop()
                        activate(i)
                    } else {
                        playbackFailed(i, src: src, container: openedContainer, engine: engine.kind, error: AVError(.decoderNotFound), stalled: false)
                    }
                }
                return
            }
        } else if blackScreenSeconds > 0 || surfaceRecoveryAttempted {
            blackScreenSeconds = 0
            surfaceRecoveryAttempted = false
        }
        // Live stall watchdog （借鉴 py 中转的卡顿换线）: a live
        // stream that keeps buffering without ever erroring
        // （斗鱼 ws 线路） re-resolves onto the next CDN line.
        // ~6 s of waiting inside a short window triggers it,
        // at most once per 25 s so lines get a fair trial.
        if isLive, hasFirstFrame, wantsPlayback, !backgrounded, !pipActive {
            if waiting {
                liveStallSeconds += 0.25
            } else {
                liveStallSeconds = max(0, liveStallSeconds - 0.125)
            }
            if liveStallSeconds >= 6,
               Date().timeIntervalSince(lastLiveStallSwitchAt) > 25 {
                liveStallSeconds = 0
                lastLiveStallSwitchAt = Date()
                notice = "直播缓冲，已自动切换线路"
                reopenCurrentStream()
                return
            }
        }
        // a minute without trouble earns a fresh failure budget
        if hasFirstFrame, !stopped, !waiting { steady += 0.25 }
        if steady >= 60, let i = readyIndex, attempts[i] != nil { attempts[i] = nil }
        let sub = engine.subtitleText ?? externalSubtitles.text(at: shown)
        if sub != telemetry.subtitle { telemetry.subtitle = sub }
        if Date().timeIntervalSince(lastTech) > 2, let i = readyIndex {
            lastTech = Date()
            let stream = chosen[i]
            let eng = engine
            Task { [weak self] in
                let t = await eng.tech(stream: stream)
                guard let self, self.engine === eng else { return }
                if t != self.telemetry.tech { self.telemetry.tech = t }
                if t.resolution != self.resolutionLabel { self.resolutionLabel = t.resolution }
                if t.hdr != self.nativeHDR {
                    self.nativeHDR = t.hdr
                }
                self.refreshMediaOptions()
                self.refreshPiP()
                self.publishNowPlaying()
            }
        }
        updatePrefetch(at: t)
        save(force: false)
    }

    func save(force: Bool) {
        guard sourceResolver == nil, !channelList else { return }
        guard let i = readyIndex, episodes.indices.contains(i) else { return }
        guard force || Date().timeIntervalSince(lastSave) > 4 else { return }
        // A seek in flight counts from its target; before the first frame the core still reports the old item's clock.
        guard hasFirstFrame || !force else { return }
        let seconds = seekHold?.target ?? (force ? engine.currentTime : time)
        guard seconds.isFinite, seconds > 0 else { return }
        lastSave = Date()
        // Deep links / season switches may carry a bare series; fill title & cover from the loaded detail.
        var rec = series
        if let d = detail {
            if rec.title.isEmpty { rec.title = d.title }
            if rec.cover.isEmpty { rec.cover = d.cover }
            if rec.episodeCount == 0 { rec.episodeCount = max(d.totalEps, d.episodes.count) }
        }
        LibraryStore.shared.record(rec, index: i, ep: episodes[i].ep, seconds: seconds, duration: duration)
        let effSource = Catalog.effectiveSource(for: series.source)
        if let pid = effSource.pluginID {
            let posMs = Int64((seconds * 1000).rounded())
            let durMs = Int64((max(0, duration) * 1000).rounded())
            PluginAccountManager.shared.reportProgressAsync(
                pluginID: pid,
                seriesId: series.seriesId,
                episodeId: episodes[i].vid,
                episodeNumber: episodes[i].ep,
                positionMs: posMs,
                durationMs: durMs,
                accumulatedMs: max(1500, posMs),
                force: force
            )
        } else if effSource == .hongguo {
            let posMs = Int64((seconds * 1000).rounded())
            HongguoWebAccount.shared.reportProgressAsync(
                seriesId: series.seriesId,
                vid: episodes[i].vid,
                episodeNumber: episodes[i].ep,
                positionMs: posMs,
                accumulatedMs: max(1500, posMs),
                force: force
            )
        }
    }
}
