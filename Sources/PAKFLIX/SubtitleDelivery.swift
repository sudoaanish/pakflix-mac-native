import Foundation

enum SubtitleDeliveryRoute: Equatable {
    case native, external, burnedIn, unsupported(String)
    static func resolve(_ stream: MediaStream, choice: PlaybackChoice) -> Self {
        // DeliveryMethod describes the negotiated rendition, not the native
        // topology of an original file. Never fetch an embedded bitmap sidecar.
        if choice.method == "Direct Play", !stream.isExternal,
           ["subrip", "srt", "webvtt", "vtt", "ass", "ssa", "pgssub", "hdmv_pgs_subtitle", "pgs", "dvdsub", "dvd_subtitle"].contains(stream.codec.lowercased()) {
            return .native
        }
        guard !stream.malformedDeliveryURL else { return .unsupported("Subtitle delivery metadata is invalid.") }
        switch stream.deliveryMethod {
        case .external:
            guard let url = stream.deliveryURL, !url.isEmpty else { return .unsupported("Subtitle delivery URL is missing.") }
            guard ["srt","subrip","vtt","webvtt","ass","ssa"].contains(stream.codec.lowercased()), stream.supportsExternalStream != false else { return .unsupported("This external subtitle format is unsupported.") }
            return .external
        case .embed, .hls: return .native
        case .encode:
            guard choice.method == "Transcode", (choice.source.defaultSubtitleIndex ?? choice.subtitleIndex) == stream.index else { return .unsupported("This subtitle requires a new server transcode selection.") }
            return .burnedIn
        case .drop: return .unsupported("The server does not deliver this subtitle for the selected quality.")
        case .invalid: return .unsupported("Subtitle delivery method is unsupported or invalid.")
        case .missing:
            // Compatibility only for unambiguous original-file playback. HLS
            // cannot inherit the original container's native track topology.
            guard choice.method == "Direct Play" else { return .unsupported("Subtitle delivery method is missing for this stream.") }
            if !stream.isExternal { return .native }
            guard let url = stream.deliveryURL, !url.isEmpty,
                  ["srt","subrip","vtt","webvtt","ass","ssa"].contains(stream.codec.lowercased()) else { return .unsupported("External subtitle delivery is unavailable.") }
            return .external
        }
    }
}

struct SubtitleOperation: Equatable {
    let request: Int
    let media: UUID
    let player: UUID
    let session: UUID
}
