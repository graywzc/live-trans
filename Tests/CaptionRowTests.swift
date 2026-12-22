import SwiftUI
import XCTest
@testable import LiveTrans

/// A caption's row: the analysis button hidden until the pointer is over the
/// row, and a click anywhere else in the row playing the video from it.
@MainActor
final class CaptionRowTests: XCTestCase {
    @Observable
    final class Model {
        var selection: Range<Int>?
        var analyzed = 0
        var sought = 0
        var isCurrent = false
        /// What a lookup of the selection would be said to be in.
        var selectedIn: String?
    }

    struct Host: View {
        @Bindable var model: Model

        var body: some View {
            let japanese = "昨日は忙しくて、昼ご飯を食べられなかった。"
            CaptionRow(
                caption: Caption(
                    id: 0, japanese: japanese, ruby: Furigana.annotate(japanese), english: "I was too busy for lunch.",
                    moment: VideoMoment(tabID: 1, url: "https://example.tv/", seconds: 754.6)
                ),
                showFurigana: true, fontSize: 20, isAnalyzed: false,
                selection: $model.selection, onAnalyze: { model.analyzed += 1 },
                onSeek: { model.sought += 1 }, isCurrent: model.isCurrent
            )
            .overlayPreferenceValue(SelectedText.Key.self) { selected in
                Color.clear
                    .allowsHitTesting(false)
                    .onChange(of: selected?.sentence) { _, sentence in model.selectedIn = sentence }
            }
            .padding(16)
            .frame(width: 400, height: 140, alignment: .topLeading)
            .background(Color.black)
            .preferredColorScheme(.dark)
        }
    }

    private let model = Model()
    private var window: NSWindow!

    override func setUp() async throws {
        window = TestScreen.window(width: 400, height: 140)
        window.contentView = NSHostingView(rootView: Host(model: model))
        window.orderFrontRegardless()
        pump()
    }

    override func tearDown() async throws {
        window.close()
    }

    func testButtonAppearsUnderThePointerAndAnalyzes() throws {
        let tracker = try hoverTracker()
        // Works with another app in front, where the captions usually are.
        XCTAssertEqual(tracker.trackingAreas.count, 1)
        XCTAssertTrue(tracker.trackingAreas[0].options.contains(.activeAlways))
        // The whole row, not only the text in it, and the highlight's margin.
        XCTAssertEqual(tracker.frame.width, 380, accuracy: 1)

        // At the row's trailing end, level with the Japanese.
        let button = CGPoint(x: 374, y: 38)
        snapshot("row-idle")
        click(button)
        XCTAssertEqual(model.analyzed, 0, "hidden, the button must not take clicks")

        tracker.mouseEntered(with: event(.mouseMoved, at: button))
        pump()
        snapshot("row-hovered")
        click(button)
        XCTAssertEqual(model.analyzed, 1)

        tracker.mouseExited(with: event(.mouseMoved, at: button))
        pump()
        click(button)
        XCTAssertEqual(model.analyzed, 1)
    }

    // The Japanese wraps after 食べ at 20 points in the 300 left beside the
    // time and the button; its first line's base text is at y 28...48, the
    // English under the second at y 100...115, and the time at x 328...358.

    func testTheTimeRunsFromTheStartToTheEnd() {
        var moment = VideoMoment(tabID: 1, url: "https://example.tv/", seconds: 91.7)
        XCTAssertEqual(CaptionRow.span(of: moment), "1:31")
        moment.end = 93.2
        XCTAssertEqual(CaptionRow.span(of: moment), "1:31–1:33")
        moment.end = 3723
        XCTAssertEqual(CaptionRow.span(of: moment), "1:31–1:02:03")
    }

    func testClickingTheJapanesePlaysFromTheSentence() throws {
        try hover()
        snapshot("row-time")
        click(CGPoint(x: 60, y: 40))
        XCTAssertEqual(model.sought, 0, "not before a double-click is ruled out")
        settle()
        XCTAssertEqual(model.sought, 1)
        XCTAssertEqual(model.analyzed, 0)
        XCTAssertNil(model.selection)
    }

    func testClickingTheEnglishTheTimeOrTheSpacePlaysFromTheSentence() throws {
        try hover()
        click(CGPoint(x: 60, y: 107))
        settle()
        XCTAssertEqual(model.sought, 1, "the English")
        click(CGPoint(x: 342, y: 42))
        settle()
        XCTAssertEqual(model.sought, 2, "the time")
        click(CGPoint(x: 250, y: 107))
        settle()
        XCTAssertEqual(model.sought, 3, "the space after the English")
        XCTAssertEqual(model.analyzed, 0)
    }

    func testASelectionInTheTranslationIsInTheJapaneseSentence() throws {
        try hover()
        click(CGPoint(x: 60, y: 107), clicks: 2)
        settle()
        XCTAssertEqual(model.selectedIn, "昨日は忙しくて、昼ご飯を食べられなかった。")
    }

    func testSelectingDoesNotPlay() throws {
        try hover()
        click(CGPoint(x: 60, y: 40), clicks: 2)
        settle()
        XCTAssertNotNil(model.selection, "double-click selects the word")
        XCTAssertEqual(model.sought, 0)

        // Clicking away dismisses the selection and does no more.
        click(CGPoint(x: 150, y: 40))
        settle()
        XCTAssertNil(model.selection)
        XCTAssertEqual(model.sought, 0)

        drag(from: CGPoint(x: 30, y: 40), to: CGPoint(x: 90, y: 40))
        settle()
        XCTAssertNotNil(model.selection, "a drag selects")
        XCTAssertEqual(model.sought, 0)
    }

    func testRowIsHighlightedUnderThePointer() throws {
        let tracker = try hoverTracker()
        let inside = CGPoint(x: 200, y: 70)
        XCTAssertEqual(brightness(at: inside), 0, accuracy: 0.02, "black until hovered")
        tracker.mouseEntered(with: event(.mouseMoved, at: inside))
        pump()
        XCTAssertGreaterThan(brightness(at: inside), 0.05, "lit under the pointer")
        tracker.mouseExited(with: event(.mouseMoved, at: inside))
        pump()
        XCTAssertEqual(brightness(at: inside), 0, accuracy: 0.02)
    }

    func testTheSentenceBeingSpokenStandsOut() throws {
        _ = try hoverTracker()
        let inside = CGPoint(x: 200, y: 70)
        model.isCurrent = true
        pump()
        snapshot("row-current")
        let fill = color(at: inside)
        XCTAssertGreaterThan(fill.greenComponent, 0.2, "a green that can't be missed")
        XCTAssertGreaterThan(fill.greenComponent, fill.redComponent * 2)
        // Outlined too: the row's edge is 6 out from the text, which starts
        // 16 in.
        XCTAssertGreaterThan(color(at: CGPoint(x: 10.5, y: 70)).greenComponent, 0.6, "no outline")
        model.isCurrent = false
        pump()
        XCTAssertEqual(brightness(at: inside), 0, accuracy: 0.02)
    }

    /// Puts the pointer over the row, as it is when the row is clicked: the
    /// highlight is showing, and must not take the click.
    private func hover() throws {
        let tracker = try hoverTracker()
        tracker.mouseEntered(with: event(.mouseMoved, at: CGPoint(x: 200, y: 70)))
        pump()
    }

    /// How light the window is at a point: 0 for black, 1 for white.
    private func brightness(at point: CGPoint) -> CGFloat {
        color(at: point).brightnessComponent
    }

    private func color(at point: CGPoint) -> NSColor {
        let view = window.contentView!
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        // The bitmap may be drawn at the screen's scale.
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        let color = rep.colorAt(x: Int(point.x * scale), y: Int(point.y * scale))!
        return color.usingColorSpace(.deviceRGB)!
    }

    /// The row's hover tracker, waited for: the hosting view may not have
    /// built the row by the end of setUp on a slow machine.
    private func hoverTracker() throws -> HoverTracker.TrackerView {
        func find(in view: NSView) -> HoverTracker.TrackerView? {
            (view as? HoverTracker.TrackerView) ?? view.subviews.lazy.compactMap(find).first
        }
        return try XCTUnwrap(TestScreen.wait { window.contentView.flatMap(find) }, "no hover tracker in the window")
    }

    private func event(_ type: NSEvent.EventType, at point: CGPoint, clicks: Int = 0) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: NSPoint(x: point.x, y: 140 - point.y), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: clicks, pressure: 1
        )!
    }

    private func click(_ point: CGPoint, clicks: Int = 1) {
        // Both before pumping: a button that tracks the mouse in a loop of its
        // own has to find the mouse-up waiting in the queue.
        for count in 1...clicks {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(event(type, at: point, clicks: count), atStart: false)
            }
        }
        pump()
    }

    private func drag(from start: CGPoint, to end: CGPoint) {
        NSApp.postEvent(event(.leftMouseDown, at: start, clicks: 1), atStart: false)
        NSApp.postEvent(event(.leftMouseDragged, at: end, clicks: 1), atStart: false)
        NSApp.postEvent(event(.leftMouseUp, at: end, clicks: 1), atStart: false)
        pump()
    }

    /// Lets a click's double-click interval pass, after which it counts.
    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(NSEvent.doubleClickInterval + 0.1))
        pump()
    }

    private func pump() {
        while let event = NSApp.nextEvent(
            matching: .any, until: Date().addingTimeInterval(0.1), inMode: .default, dequeue: true
        ) {
            NSApp.sendEvent(event)
        }
    }

    private func snapshot(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"], let view = window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }
}
