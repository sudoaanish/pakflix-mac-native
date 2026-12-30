import AppKit
import AVFoundation
import SwiftUI
import NativePlayer

@MainActor
final class PlayerHost: ObservableObject {
    let view = PFMpvView(frame: .zero)
    let power = PlaybackPowerController()
    @Published var sleepPrevention = "Inactive"
    @Published var position = 0.0
    @Published var duration = 0.0
    @Published var isPlaying = false
    @Published var mediaOpened = false
    @Published var firstFrame = false
    @Published private(set) var audioStarted = false
    @Published private(set) var embeddedChapters: [MediaChapter] = []
    private var didReadAudioChapters = false
    private var nativeAudio: AudiobookAVPlayer?
    @Published private(set) var audiobookAudioLevels: AudiobookAudioLevels?
    private var audiobookLighting = false
    private var audiobookLeveling = false
    func configureAudiobookEffects(lighting: Bool, leveling: Bool) {
        audiobookLighting = lighting
        audiobookLeveling = leveling
        if audioStarted { nativeAudio?.configureEffects(lighting: lighting, leveling: leveling) }
    }

    var usesNativeAudiobook: Bool { nativeAudio != nil }
    var embeddedAudiobookDescription: String? { nativeAudio?.summary ?? (nativeAudio == nil ? view.audiobookDescription : nil) }
    var playbackStarted: Bool { usesNativeAudiobook || view.audioOnly ? audioStarted : firstFrame }
    @Published var isPaused = false
    @Published var isBuffering = false
    @Published var endedNormally = false
    @Published var volume = 100
    @Published var speed = 1.0
    @Published var activeOutput = ""
    @Published var inputChannels = ""
    @Published var outputChannels = ""
    @Published var videoCodec = ""
    @Published var pixelFormat = ""
    @Published var hardwareDecoder = ""
    @Published var droppedFrames = 0
    @Published var audioTracks: [[String: Any]] = []
    @Published var subtitleTracks: [[String: Any]] = []
    @Published var error = ""
    @Published var subtitleError = ""
    @Published var audioMode: String = AppEnvironment.current.audioPreference()
#if PAKFLIX_SECURE_MEDIA_GATEWAY
    private(set) var gatewaySetupSeconds = 0.0
    let delivery: PlaybackDeliveryOwner
    private var sleepObserver: PlaybackSleepObserver?
    private var terminalDeliveryError: String?
    private var terminalHandled = false
#endif
    private var playbackRequested = false
    private(set) var mediaAttemptID = UUID()
    private var transport = PlaybackTransportPolicy()
    @Published var transportState = "Stopped"
    @Published var powerTransitionReason = "Not started"
    var playbackIntent: String { playbackRequested ? (isPaused ? "Paused" : "Play") : "Stop" }
    private var pendingURL: URL?
    private var pendingStart = 0.0

    init(deliveryOwner: PlaybackDeliveryOwner? = nil) {
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        delivery = deliveryOwner ?? PlaybackDeliveryOwner()
        view.configureGatewayMedia("mov")
        delivery.failed = { [weak self] in self?.failSecurePlayback() }
        sleepObserver = PlaybackSleepObserver { [weak self] in
            Task { @MainActor [weak self] in self?.failSecurePlayback() }
        }
#endif
        view.stateDidChange = { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
    }

    func load(_ choice: PlaybackChoice, owner: SessionContext, start: Double, preferNativeAudiobook: Bool = true) async throws {
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        terminalDeliveryError = nil
        let descriptor = try PlaybackMediaDescriptor(choice: choice, owner: owner)
        let setup = DispatchTime.now().uptimeNanoseconds
        let (url, attempt) = try await delivery.prepare(descriptor, owner: owner)
        gatewaySetupSeconds = Double(DispatchTime.now().uptimeNanoseconds - setup) / 1e9
        try Task.checkCancellation(); try owner.check()
        try delivery.activate(attempt, owner: owner)
        if preferNativeAudiobook, audioMode != "CoreAudio", AudiobookAVPlayer.supports(choice),
           descriptor.kind == .media {
            loadAudiobook(url, start: start)
            return
        }
        stopNativeAudiobook()
        view.configureGatewayMedia(descriptor.demuxer)
        loadNative(url, start: start, audioOnly: choice.item.isAudiobook)
        if !error.isEmpty { delivery.stop(); throw GatewayError.transport }
#else
        loadNative(choice.url, start: start, audioOnly: choice.item.isAudiobook)
#endif
    }
    func cancelMediaPreparation() {
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        delivery.cancelPreparation()
#endif
    }
    // Legacy entry point remains usable only in non-gateway builds.
    func load(_ url: URL, start: Double) {
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        terminalDeliveryError = "Secure media ownership is required."
        error = terminalDeliveryError!
#else
        loadNative(url, start: start)
#endif
    }
    private func loadNative(_ url: URL, start: Double, audioOnly: Bool = false) {
        let changedMode = view.audioOnly != audioOnly
        view.audioOnly = audioOnly
        audioStarted = false
        embeddedChapters = []
        didReadAudioChapters = false
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        terminalHandled = false
#endif
        mediaAttemptID = UUID()
        playbackRequested = true
        pendingURL = url
        pendingStart = start
        view.loadURL(url.absoluteString, startSeconds: start, audioOutput: audioMode)
        if changedMode { setSpeed(1) }
        refresh()
    }

    private func loadAudiobook(_ url: URL, start: Double) {
        stopNativeAudiobook()
        playbackRequested = false
        view.stopPlayback()
        refresh()
        mediaAttemptID = UUID()
        playbackRequested = true
        transport = PlaybackTransportPolicy()
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        terminalHandled = false
#endif
        position = start
        speed = 1
        nativeAudio = AudiobookAVPlayer(url: url, start: start, speed: speed, volume: volume) { [weak self] in
            self?.refresh()
        }
        refresh()
    }

    private func stopNativeAudiobook() {
        nativeAudio?.stop()
        nativeAudio = nil
        audiobookAudioLevels = nil
    }

    private func refreshAudiobook(_ audio: AudiobookAVPlayer) {
        let time = audio.player.currentTime().seconds
        let length = audio.item.duration.seconds
        let playing = audio.player.timeControlStatus == .playing
        let opened = audio.item.status == .readyToPlay
        let failed = audio.item.status == .failed || audio.seekFailed
        if let target = audio.seekTarget { position = target }
        else if time.isFinite { position = max(0, time) }
        if length.isFinite && length > 0 { duration = length }
        if playing && audio.seekTarget == nil && opened && !audioStarted {
            audioStarted = true
            audio.loadMetadata()
            audio.configureEffects(lighting: audiobookLighting, leveling: audiobookLeveling)
        }
        if embeddedChapters != audio.chapters { embeddedChapters = audio.chapters }
        if playing, audiobookLighting, let levels = audio.audioLevels {
            let previous = audiobookAudioLevels ?? levels
            let smoothed = AudiobookAudioLevels(left: previous.left * 0.72 + levels.left * 0.28,
                                                right: previous.right * 0.72 + levels.right * 0.28)
            if audiobookAudioLevels != smoothed { audiobookAudioLevels = smoothed }
        }
        if isPlaying != playing { isPlaying = playing }
        if mediaOpened != opened { mediaOpened = opened }
        if isPaused == audio.wantsPlayback { isPaused = !audio.wantsPlayback }
        let buffering = !audio.ended && !failed && (audio.seekTarget != nil || (audio.wantsPlayback && !playing))
        if isBuffering != buffering { isBuffering = buffering }
        if endedNormally != audio.ended { endedNormally = audio.ended }
        if activeOutput != "AVPlayer" { activeOutput = "AVPlayer" }
        if failed && error.isEmpty { error = "AVPlayer could not open or seek this audiobook." }
        let state = audio.ended ? "Ended" : failed ? "Error" : buffering ? "Buffering" : playing ? "Playing" : "Paused"
        if transportState != state { transportState = state }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        if !terminalHandled && (audio.ended || failed) {
            terminalHandled = true
            delivery.stop()
        }
#endif
    }

    func beginMediaReplacement() { transport.beginReplacement(now: ProcessInfo.processInfo.systemUptime); refresh() }
    func finishMediaReplacement() { transport.finishReplacement(); refresh() }

    func setAudioMode(_ mode: String) {
        beginMediaReplacement(); mediaAttemptID = UUID()
        audioMode = mode
        AppEnvironment.current.preferences.set(mode, forKey: "audioOutput")
        view.setAudioOutputAndReload(mode)
        refresh()
    }

    func toggle() {
        if let nativeAudio { nativeAudio.toggle() }
        else { view.togglePause() }
        refresh()
    }
    func seek(_ seconds: Double) {
        if let nativeAudio { nativeAudio.seek(seconds) }
        else { view.seek(to: seconds) }
        position = seconds
    }
    func seekBy(_ seconds: Double) {
        if usesNativeAudiobook { seek(max(0, min(position + seconds, duration))) }
        else { view.seek(by: seconds); refresh() }
    }
    @Published private(set) var volumeFeedback = 0
    private var lastAudibleVolume = 100

    func adjustKeyboardVolume(by step: Int) {
        setVolume(volume + step)
        volumeFeedback += 1
    }

    func toggleKeyboardMute() {
        setVolume(volume == 0 ? lastAudibleVolume : 0)
        volumeFeedback += 1
    }

    func setVolume(_ value: Int) {
        let value = min(100, max(0, value))
        if volume > 0 && value == 0 { lastAudibleVolume = volume }

        if let nativeAudio {
            volume = max(0, min(100, value))
            nativeAudio.player.volume = Float(volume) / 100
        } else { view.setPlayerVolume(value); refresh() }
    }
    func setSpeed(_ value: Double) {
        speed = value
        if let nativeAudio { nativeAudio.setSpeed(value) }
        else { view.setPlaybackSpeed(value) }
    }
    func audioTrack(_ id: Int) { view.selectAudioTrack(id); refresh() }
    func audioSourceIndex(_ index: Int, ordinal: Int) { view.selectAudioSourceIndex(index, ordinal: ordinal); refresh() }
    func subtitleTrack(_ id: Int) { view.selectSubtitleTrack(id); refresh() }
    func subtitleSourceIndex(_ index: Int, ordinal: Int) { view.selectSubtitleSourceIndex(index, ordinal: ordinal); refresh() }
    func trySubtitleSourceIndex(_ index: Int, ordinal: Int, rendition: Bool) -> Bool {
        let selected = view.trySelectSubtitleSourceIndex(index, ordinal: ordinal, preferOrdinal: rendition)
        refresh(); return selected
    }
    func addExternalSubtitle(_ url: URL) {
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        subtitleError = "Session-owned subtitle delivery is required."
#else
        view.addExternalSubtitle(url.absoluteString); refresh()
#endif
    }
    func addSessionSubtitle(_ url: URL, owner: SessionContext) throws {
        try owner.check()
        let folder = owner.subtitleFolder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard url.isFileURL, url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(folder) else { throw GatewayError.unauthorized }
        view.addExternalSubtitle(url.absoluteString); refresh()
    }
    func stop() {
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        delivery.stop(); terminalHandled = true; terminalDeliveryError = nil
#endif
        mediaAttemptID = UUID(); transport.reset()
        playbackRequested = false; power.release(); stopNativeAudiobook(); view.stopPlayback(); pendingURL = nil; refresh() }

    func refresh() {
        // A retired media callback must not republish the previous title's state
        // or reacquire a power assertion after authentication teardown.
        guard playbackRequested else {
            if position != 0 { position = 0 }
            if duration != 0 { duration = 0 }
            if isPlaying != false { isPlaying = false }
            if mediaOpened != false { mediaOpened = false }
            if firstFrame { firstFrame = false }
            if audioStarted { audioStarted = false }
            if !embeddedChapters.isEmpty { embeddedChapters = [] }
            if isPaused != false { isPaused = false }
            if isBuffering != false { isBuffering = false }
            if endedNormally != false { endedNormally = false }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
            if error != terminalDeliveryError ?? "" { error = terminalDeliveryError ?? "" }
#else
            if error != "" { error = "" }
#endif
            if subtitleError != "" { subtitleError = "" }
            if activeOutput != "" { activeOutput = "" }
            if inputChannels != "" { inputChannels = "" }
            if outputChannels != "" { outputChannels = "" }
            if videoCodec != "" { videoCodec = "" }
            if pixelFormat != "" { pixelFormat = "" }
            if hardwareDecoder != "" { hardwareDecoder = "" }
            if droppedFrames != 0 { droppedFrames = 0 }
            if sleepPrevention != "Inactive" { sleepPrevention = "Inactive" }
            if !audioTracks.isEmpty { audioTracks = [] }
            if !subtitleTracks.isEmpty { subtitleTracks = [] }
            power.release()
            transportState = "Stopped"
            if powerTransitionReason != power.transitionReason { powerTransitionReason = power.transitionReason }
            return
        }
        if let nativeAudio { refreshAudiobook(nativeAudio); return }
        if position != view.positionSeconds { position = view.positionSeconds }
        if duration != view.durationSeconds { duration = view.durationSeconds }
        if isPlaying != view.playing { isPlaying = view.playing }
        if mediaOpened != view.mediaOpened { mediaOpened = view.mediaOpened }
        if firstFrame != view.firstFrame { firstFrame = view.firstFrame }
        if view.audioOnly {
            if audioStarted != view.audioStarted { audioStarted = view.audioStarted }
            if audioStarted && !didReadAudioChapters {
                didReadAudioChapters = true
                embeddedChapters = AudiobookChapters.embedded(view.chapters)
            }
        }
        if isPaused != view.paused { isPaused = view.paused }
        if isBuffering != view.buffering { isBuffering = view.buffering }
        if endedNormally != view.endedNormally { endedNormally = view.endedNormally }
        if volume != Int(view.volume) { volume = Int(view.volume) }
        if activeOutput != view.activeAudioOutput { activeOutput = view.activeAudioOutput }
        if inputChannels != view.inputAudioChannels { inputChannels = view.inputAudioChannels }
        if outputChannels != view.outputAudioChannels { outputChannels = view.outputAudioChannels }
        if videoCodec != view.videoDecoder { videoCodec = view.videoDecoder }
        if pixelFormat != view.videoFormat { pixelFormat = view.videoFormat }
        if hardwareDecoder != view.hardwareDecoder { hardwareDecoder = view.hardwareDecoder }
        if droppedFrames != Int(view.droppedFrames) { droppedFrames = Int(view.droppedFrames) }
        let newaudioTracks = view.audioTracks
        if !NSArray(array: audioTracks).isEqual(to: newaudioTracks) { audioTracks = newaudioTracks }
        let newsubtitleTracks = view.subtitleTracks
        if !NSArray(array: subtitleTracks).isEqual(to: newsubtitleTracks) { subtitleTracks = newsubtitleTracks }
        if subtitleError != view.subtitleError { subtitleError = view.subtitleError }
        if error != view.lastError { error = view.lastError }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        if !terminalHandled && (endedNormally || !error.isEmpty) { terminalHandled = true; delivery.stop() }
#endif
        let decision = transport.decision(requested: playbackRequested, opened: mediaOpened, frame: playbackStarted,
            paused: isPaused, idle: view.idle, ended: endedNormally, failed: !error.isEmpty,
            seeking: view.seeking, buffering: isBuffering, position: position, now: ProcessInfo.processInfo.systemUptime)
        if transportState != decision.reason { transportState = decision.reason }
        power.update(playing: decision.hold && !view.audioOnly, reason: view.audioOnly ? "Audio only" : decision.reason)
        if powerTransitionReason != power.transitionReason { powerTransitionReason = power.transitionReason }
        if sleepPrevention != power.error ?? (power.isHoldingAssertion ? "Active" : "Inactive") { sleepPrevention = power.error ?? (power.isHoldingAssertion ? "Active" : "Inactive") }
    }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
    private func failSecurePlayback() {
        mediaAttemptID = UUID(); transport.reset()
        terminalHandled = true; delivery.stop(); playbackRequested = false; power.release(); stopNativeAudiobook(); view.stopPlayback(); refresh()
        terminalDeliveryError = "Secure playback ended. Retry to prepare a new playback session."
        error = terminalDeliveryError!
    }

#endif

}

struct PlayerSurface: NSViewRepresentable {
    @ObservedObject var host: PlayerHost
    func makeNSView(context: Context) -> PFMpvView { host.view }
    func updateNSView(_ nsView: PFMpvView, context: Context) { }
}
