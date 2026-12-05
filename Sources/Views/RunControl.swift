import SwiftUI

/// What the big button under the captions does now. Start or Load before a
/// session; Pause while the host works over the video; Resume once it is
/// held. Stop sits beside the last two and ends the session.
enum RunControl: Equatable {
    case start, load, pause, resume

    /// - isRunning: a session with the host is up.
    /// - isPaused: the step is held (also before the first Start).
    /// - hasJob: the host has a job over the video, to hold or go on with.
    /// - processed: Default, and the host kept captions of this video.
    static func primary(isRunning: Bool, isPaused: Bool, hasJob: Bool, processed: Bool) -> RunControl {
        if isRunning {
            if !isPaused { return .pause }
            // Held with nothing to go on with (a video that would not
            // open): Start again, not Resume.
            if hasJob { return .resume }
        }
        return processed ? .load : .start
    }

    var title: String {
        switch self {
        case .start: "Start"
        case .load: "Load"
        case .pause: "Pause"
        case .resume: "Resume"
        }
    }

    var symbol: String {
        switch self {
        case .start, .resume: "play.fill"
        case .load: "tray.and.arrow.down.fill"
        case .pause: "pause.fill"
        }
    }

    var help: String {
        switch self {
        case .start: "Fetch the Chrome video's audio and caption it"
        case .load: "Show this video's captions from what the host kept of it, making only what is missing"
        case .pause: "Hold the host's work on this video where it is; the audio is still fetched, and Resume goes on at once"
        case .resume: "Let the host go on with this video from where it was held"
        }
    }
}

/// The big button, and Stop beside it while a session is up: Pause and
/// Resume keep the session, Stop ends it and lets the host go.
struct RunButtons: View {
    let control: RunControl
    let showsStop: Bool
    let onPrimary: () -> Void
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onPrimary) {
                Label(control.title, systemImage: control.symbol)
                    .font(.headline)
                    .frame(maxWidth: 240)
                    .padding(.vertical, 4)
            }
            .tint(control == .pause ? .orange : .green)
            .keyboardShortcut(.return, modifiers: .command)
            .help(control.help)
            if showsStop {
                Button(action: onStop) {
                    Image(systemName: "stop.fill")
                        .font(.headline)
                        .padding(.vertical, 4)
                }
                .tint(.red)
                .keyboardShortcut(".", modifiers: .command)
                .help("Stop: end captioning and let the host go (⌘.)")
                .accessibilityLabel("Stop")
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }
}
