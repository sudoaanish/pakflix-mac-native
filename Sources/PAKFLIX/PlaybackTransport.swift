import Foundation

/// Power decisions follow the owned transport, not a startup milestone or the
/// order in which historical native events happen to be drained.
struct PlaybackTransportPolicy {
    private(set) var activated = false
    private var lastPosition = -1.0
    private var lastProgress = 0.0
    private(set) var replacing = false
    var stallLimit: TimeInterval = 120
    mutating func beginReplacement(now: TimeInterval) { replacing = true; lastProgress = now }
    mutating func finishReplacement() { replacing = false }
    mutating func reset() { self = Self() }
    mutating func decision(requested: Bool, opened: Bool, frame: Bool, paused: Bool,
                           idle: Bool, ended: Bool, failed: Bool, seeking: Bool,
                           buffering: Bool, position: Double, now: TimeInterval) -> (hold: Bool, reason: String) {
        guard requested else { return (false,"Stopped") }
        guard !failed && !ended else { return (false, failed ? "Playback failure" : "Completed") }
        if frame && opened && !idle { activated = true }
        if position.isFinite && position != lastPosition { lastPosition = position; lastProgress = now }
        guard !paused else { return (false,"Paused") }
        guard activated else { return (false,"Waiting for video") }
        guard now - lastProgress < stallLimit else { return (false,"Playback stalled") }
        if replacing { return (true,"Replacing media") }
        guard opened && !idle else { return (false,"Native player idle") }
        return (true, seeking ? "Seeking" : buffering ? "Buffering" : "Playing")
    }
}
