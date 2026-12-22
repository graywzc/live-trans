import SwiftUI
import XCTest
@testable import LiveTrans

/// The real view in a real window, driven by mouse events: what the geometry
/// tests can't show is whether the events arrive at all.
@MainActor
final class SelectionInteractionTests: XCTestCase {
    @Observable
    final class Model {
        var selection: Range<Int>?
        var lookedUp: [String] = []
        /// The sentence each was selected in.
        var lookedUpIn: [String?] = []
        var grammar: [String] = []
        var analyzed: [String] = []
        var quoted: [String] = []
        /// The caption list's pill has Analyze; the analysis panel's doesn't.
        var offersAnalyze = false
    }

    struct Host: View {
        @Bindable var model: Model

        // As the captions are laid out: a row of a lazy stack in a scroll
        // view, under another row whose text takes clicks of its own. The
        // actions float over that row.
        var body: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Text("The caption before")
                        .font(.system(size: 16))
                        .textSelection(.enabled)
                        .frame(height: 60)
                    FuriganaText(
                        tokens: Furigana.annotate("食べる、学校"), fontSize: 20,
                        selection: $model.selection
                    )
                }
                .padding(.horizontal, 16)
            }
            .selectionActions(
                onLookUp: { text, sentence in model.lookedUp.append(text); model.lookedUpIn.append(sentence) },
                onAnalyze: model.offersAnalyze ? { model.analyzed.append($0) } : nil, onGrammar: { model.grammar.append($0) },
                onQuote: { model.quoted.append($0) }
            )
            .foregroundStyle(.white)
            .frame(width: 400, height: 140)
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
        // The clicks go by position, so the text has to be laid out before
        // the first: the hosting view may not have built it by now on a
        // slow machine. The FuriganaText's pointer tracker is the view that
        // takes them; it is private to the view, so it is found by name.
        func tracker(in view: NSView) -> NSView? {
            String(reflecting: type(of: view)).contains("PointerTracker")
                ? view : view.subviews.lazy.compactMap(tracker).first
        }
        _ = try XCTUnwrap(TestScreen.wait { window.contentView.flatMap(tracker) }, "no pointer tracker in the window")
    }

    override func tearDown() async throws {
        window.close()
    }

    // The base text starts at x 16; its row is below the 60 of the row before
    // and the reading row, so y 82 is inside it. Kana and kanji are about 19 wide and
    // the comma half that, which puts 学校 at x 84...122.

    func testDoubleClickSelectsTheWholeWord() {
        click(x: 50, y: 82, count: 2)
        XCTAssertEqual(model.selection, 0..<3)
    }

    func testDragSelectsCharacters() {
        mouse(.leftMouseDown, x: 37, y: 82)
        mouse(.leftMouseDragged, x: 60, y: 82)
        mouse(.leftMouseDragged, x: 104, y: 82)
        mouse(.leftMouseUp, x: 104, y: 82)
        XCTAssertEqual(model.selection, 1..<5)
    }

    func testClickDismissesTheSelection() {
        click(x: 50, y: 82, count: 2)
        click(x: 110, y: 82)
        XCTAssertNil(model.selection)
    }

    func testJishoButtonLooksUpTheSelection() {
        click(x: 110, y: 82, count: 2)
        XCTAssertEqual(model.selection, 4..<6)
        snapshot("selected")
        // On "Jisho", at the pill's left end.
        click(x: 55, y: 44)
        XCTAssertEqual(model.lookedUp, ["学校"])
        XCTAssertEqual(model.lookedUpIn, ["食べる、学校"])
    }

    func testGrammarButtonAsksAboutTheSelection() {
        click(x: 110, y: 82, count: 2)
        snapshot("grammar")
        // Between Jisho and Copy.
        click(x: 125, y: 44)
        XCTAssertEqual(model.grammar, ["学校"])
        XCTAssertTrue(model.lookedUp.isEmpty)
    }

    func testAnalyzeButtonAnalyzesTheSelection() {
        model.offersAnalyze = true
        pump()
        click(x: 110, y: 82, count: 2)
        snapshot("analyze")
        // Right after Jisho, where Grammar is without it.
        click(x: 125, y: 44)
        XCTAssertEqual(model.analyzed, ["学校"])
        XCTAssertTrue(model.grammar.isEmpty)
        XCTAssertTrue(model.lookedUp.isEmpty)
    }

    func testQuoteButtonQuotesTheSelection() {
        click(x: 110, y: 82, count: 2)
        snapshot("quote")
        // Between Grammar and Copy.
        click(x: 200, y: 44)
        XCTAssertEqual(model.quoted, ["学校"])
        XCTAssertTrue(model.grammar.isEmpty)
        XCTAssertTrue(model.lookedUp.isEmpty)
    }

    func testCopyCommandCopiesTheSelection() throws {
        // The clipboard is the machine's own; it gets back what it held.
        let pasteboard = NSPasteboard.general
        let held = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let held { pasteboard.setString(held, forType: .string) }
        }
        pasteboard.clearContents()

        click(x: 110, y: 82, count: 2)
        // As ⌘C sends it: to the first responder, by way of the Edit menu.
        let responder = try XCTUnwrap(window.firstResponder)
        XCTAssertTrue(responder.tryToPerform(#selector(NSText.copy(_:)), with: nil))
        XCTAssertEqual(pasteboard.string(forType: .string), "学校")
    }

    func testCopyCommandIsOffWithNothingSelected() throws {
        click(x: 110, y: 82)
        let copy = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let responder = try XCTUnwrap(window.firstResponder as? NSMenuItemValidation)
        XCTAssertFalse(responder.validateMenuItem(copy))
        click(x: 110, y: 82, count: 2)
        XCTAssertTrue(responder.validateMenuItem(copy))
    }

    private func click(x: CGFloat, y: CGFloat, count: Int = 1) {
        for clicks in 1...count {
            mouse(.leftMouseDown, x: x, y: y, clicks: clicks)
            mouse(.leftMouseUp, x: x, y: y, clicks: clicks)
        }
    }

    /// Posted rather than sent: a SwiftUI button tracks the mouse in a loop of
    /// its own, which has to find the mouse-up waiting in the queue.
    private func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat, clicks: Int = 1) {
        let event = NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: 140 - y), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: clicks, pressure: 1
        )!
        NSApp.postEvent(event, atStart: false)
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
