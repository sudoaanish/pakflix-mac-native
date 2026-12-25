#if PAKFLIX_GATEWAY_TEST && PAKFLIX_SECURE_MEDIA_GATEWAY
import AppKit

/// Explicit synthetic-only IPC in the disposable development variant. This is
/// not a playback route, setting, HTTP endpoint or credential-store adapter.
private final class SyntheticPersistence: SessionPersisting {
    var state: AuthenticationState = .neverAuthenticated
    func load() throws -> Session? { nil }
    func save(_ session: Session) throws { state = .active }
    func signOut() throws { state = .signedOut }
    func expire() throws { state = .expired }
}
@MainActor
final class GatewaySyntheticDriver {
    static var requested: Bool { CommandLine.arguments.contains("--synthetic-driver") }
    let model: AppModel
    private let scratch: URL
    init() {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("pakflix-c2-synthetic-" + UUID().uuidString)
        var configuration=GatewayConfiguration();configuration.upstreamTimeoutSeconds=2
        let player=PlayerHost(deliveryOwner:PlaybackDeliveryOwner(configuration:configuration))
        model = AppModel(api: JellyfinAPI(metadataRoot:scratch,subtitleRoot:scratch.appendingPathComponent("subtitles")), persistence:SyntheticPersistence(),startBackgroundTasks:false,playerHost:player)
    }
    private func output(_ value: [String:Any]) {
        if let data = try? JSONSerialization.data(withJSONObject:value, options:[.sortedKeys]) { print(String(decoding:data,as:UTF8.self)); fflush(stdout) }
    }
    func run() async {
        output(["ready":true,"route":PlaybackDeliveryBuild.diagnostic])
        while let line = await Task.detached(operation: { readLine() }).value {
            do {
                guard line.utf8.count < 32768, let data=line.data(using:.utf8),let c=try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw GatewayError.invalidRequest }
                switch c["op"] as? String {
                case "start":
                    model.stopPlayback(report:false)
                    let origin=c["origin"] as? String ?? "", token=c["token"] as? String ?? ""
                    let u=try NetworkPolicy.parseAbsolute(origin)
                    guard ["127.0.0.1","[::1]","::1"].contains(u.host ?? ""),token.hasPrefix("synthetic-") else { throw GatewayError.unauthorized }
                    try GatewayFixtureTLS.shared.install((c["fixtureCA"] as? String).flatMap { Data(base64Encoded:$0) })
                    model.activateSyntheticSession(Session(serverUrl:origin,serverName:"Synthetic",userId:"fixture",userName:"Synthetic",accessToken:token,deviceId:"fixture"))
                    model.player.setVolume(0)
                case "injectHeader": model.player.view.installSyntheticHeader("X-Emby-Token: synthetic-injected-old-option")
                case "unsafeLoad": model.player.load(URL(string:"http://127.0.0.1:24681/rejected?api_key=synthetic-rejected")!,start:0)
                case "play":
                    guard let item=c["item"] as? [String:Any] else { throw GatewayError.invalidRequest }
                    model.errorMessage="";model.play(MediaItem(item),startSeconds:c["position"] as? Double)
                case "quality": model.changeQuality(c["bitrate"] as? Int)
                case "subtitle": model.selectSubtitleStream(c["index"] as? Int)
                case "subtitleRetry": model.selectSubtitleStream(model.selectedSubtitleIndex)
                case "audio": model.selectAudioStream(c["index"] as? Int ?? 1)
                case "output": model.changeAudioOutput(c["mode"] as? String ?? "Automatic")
                case "pause": model.player.toggle()
                case "seek": model.player.seek(c["position"] as? Double ?? 0)
                case "speed": model.player.setSpeed(c["value"] as? Double ?? 1)
                case "repeat": model.repeatOne=c["value"] as? Bool ?? false
                case "retry": if let item=model.requestedItem ?? model.currentChoice?.item { model.play(item) }
                case "stop": model.stopPlayback()
                case "invalidate": model.api.context?.invalidate()
                case "signOut": model.signOut()
                case "sleep": NSWorkspace.shared.notificationCenter.post(name:NSWorkspace.willSleepNotification,object:nil)
                case "capability":
                    guard let r=model.player.delivery.current,let choice=model.currentChoice,let owner=model.api.context else { throw GatewayError.revoked }
                    let d=try PlaybackMediaDescriptor(choice:choice,owner:owner)
                    output(["url":try await r.resource(d.address.absoluteString,kind:d.kind).absoluteString]);continue
                case "stats":
                    let p=model.player
                    var metrics:[String:Any] = ["setupSeconds":p.gatewaySetupSeconds]
                    if let current=p.delivery.current {
                        let d=await current.diagnostics()
                        metrics["firstUpstreamByteSeconds"]=d.firstUpstreamByteSeconds
                        metrics["firstDownstreamByteSeconds"]=d.firstDownstreamByteSeconds
                        metrics["clients"]=d.clients;metrics["resources"]=d.registry.entries;metrics["cacheBytes"]=d.registry.bytes;metrics["bytes"]=d.bytes
                    }
                    output(["route":PlaybackDeliveryBuild.diagnostic,"opened":p.mediaOpened,"frame":p.firstFrame,"paused":p.isPaused,"position":p.position,"duration":p.duration,"error":p.error,"modelError":model.errorMessage ?? "","loading":model.playbackLoading,"method":model.currentChoice?.method ?? "","bitrate":model.qualityBitrate ?? 0,"generation":p.delivery.current?.playbackID.uuidString ?? "","codec":p.videoCodec,"hwdec":p.hardwareDecoder,"audio":p.activeOutput,"drops":p.droppedFrames,"metrics":metrics,"security":p.view.mediaSecurityDiagnostics(),"audioTracks":p.audioTracks.count,"subTracks":p.subtitleTracks.count,"externalSubtitleCount":p.subtitleTracks.filter { ($0["external"] as? NSNumber)?.boolValue == true }.count,"activeSubtitle":model.activeSubtitleIndex ?? -1,"subtitleError":p.subtitleError,"subtitleStatus":model.subtitleStatus,"subtitleLoading":model.subtitleLoading,"requestedSubtitle":model.selectedSubtitleIndex ?? -1,"powerHeld":p.power.isHoldingAssertion,"powerCount":PlaybackPowerController.processAssertionCount() ?? -1,"powerReason":p.power.transitionReason,"transport":p.transportState,"intent":p.playbackIntent]);continue
                case "quit": model.stopPlayback(report:false);model.api.retire();NSApp.terminate(nil);return
                default: throw GatewayError.invalidRequest
                }
                output(["accepted":true])
            } catch { output(["error":"Synthetic command failed safely."]) }
        }
        model.stopPlayback(report:false);model.api.retire();NSApp.terminate(nil)
    }
    deinit { try? FileManager.default.removeItem(at:scratch) }
}
#endif
