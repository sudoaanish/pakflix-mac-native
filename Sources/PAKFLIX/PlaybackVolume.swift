import AppKit
import SwiftUI

struct PlaybackVolumeOverlay: ViewModifier {
    @ObservedObject var player: PlayerHost
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var pulsing = false
    @State private var feedback: Int?
    private let heights: [CGFloat] = [9, 13, 19, 25, 19, 13, 17, 25, 31, 25, 19, 13, 19, 25, 18, 12, 17, 23, 16, 10]

    func body(content: Content) -> some View {
        content.overlay(alignment: .topTrailing) {
            if visible {
                VStack(spacing: 8) {
                    HStack {
                        Text("Player Volume")
                        Spacer()
                        Text(player.volume == 0 ? "Muted" : "\(player.volume)%").monospacedDigit()
                    }.font(.subheadline.weight(.semibold))
                    HStack(spacing: 5) {
                        ForEach(heights.indices, id: \.self) { index in
                            let lit = index < (player.volume + 2) / 5
                            Capsule().fill(lit ? Brand.green : .white.opacity(0.2))
                                .frame(width: 5, height: heights[index])
                                .scaleEffect(y: lit && pulsing ? 1.14 : 1)
                        }
                    }.frame(height: 35)
                }.fixedSize(horizontal: true, vertical: false)
                    .padding(14).modifier(FloatingSurface())
                    .padding(.top, 82).padding(.trailing, 24)
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: -6)))
                    .accessibilityHidden(true)
            }
        }
            .onChange(of: player.volumeFeedback) { _, value in feedback = value }
            .task(id: feedback) {
                guard feedback != nil else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                    visible = true
                    pulsing = !reduceMotion
                }
                try? await Task.sleep(for: .milliseconds(140))
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { pulsing = false }
                try? await Task.sleep(for: .milliseconds(1560))
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { visible = false }
            }
    }
}

@MainActor
func handleVolumeKey(_ event: NSEvent, player: PlayerHost) -> Bool {
    let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
    guard modifiers.isEmpty, player.mediaOpened, event.window?.attachedSheet == nil,
          !(event.window?.firstResponder is NSTextView), !(event.window?.firstResponder is NSSlider) else { return false }
    switch event.keyCode {
    case 125: player.adjustKeyboardVolume(by: -5)
    case 126: player.adjustKeyboardVolume(by: 5)
    case 46:
        if !event.isARepeat { player.toggleKeyboardMute() }
    default: return false
    }
    return true
}
