import Observation
import SwiftUI

/// What the side panel shows for each video: its own analyses and its own
/// Jisho page, turned to as the video is. What is being written for a video
/// gone over from goes on, and is there when it is gone back to. In memory
/// only, like the rest of a session.
@MainActor
@Observable
final class SidePanelBook {
    private struct Pages {
        let analyzer: SentenceAnalyzer
        let jisho: JishoBrowser
    }

    private(set) var analyzer: SentenceAnalyzer
    private(set) var jisho: JishoBrowser
    /// Those of the videos gone over from, by page.
    @ObservationIgnored private var kept: [String: Pages] = [:]
    @ObservationIgnored private let makeAnalyzer: @MainActor () -> SentenceAnalyzer

    init(makeAnalyzer: @escaping @MainActor () -> SentenceAnalyzer = { SentenceAnalyzer() }) {
        self.makeAnalyzer = makeAnalyzer
        analyzer = makeAnalyzer()
        jisho = JishoBrowser()
    }

    /// Puts what is shown away as the video at `old`'s, and shows that of
    /// the one at `new`, blank the first time.
    func turn(from old: String, to new: String) {
        guard old != new else { return }
        kept[old] = Pages(analyzer: analyzer, jisho: jisho)
        let next = kept.removeValue(forKey: new) ?? Pages(analyzer: makeAnalyzer(), jisho: JishoBrowser())
        analyzer = next.analyzer
        jisho = next.jisho
    }

    /// Lets go those of videos whose page is not among `open`.
    func keep(only open: Set<String>) {
        for (page, pages) in kept where !open.contains(page) {
            pages.analyzer.cancel()
            kept[page] = nil
        }
    }
}

/// The window's content with the side panel of the video it is on.
struct CaptionsRoot: View {
    let book: SidePanelBook

    var body: some View {
        ContentView()
            .environment(book.jisho)
            .environment(book.analyzer)
    }
}
