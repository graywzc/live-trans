import SwiftUI
import XCTest
@testable import LiveTrans

/// The big button under the captions: Start or Load, then Pause, then
/// Resume, and Start again where a held session has nothing to go on with.
final class RunControlTests: XCTestCase {
    func testBeforeASessionItStartsOrLoads() {
        XCTAssertEqual(RunControl.primary(isRunning: false, isPaused: true, hasJob: false, processed: false), .start)
        XCTAssertEqual(RunControl.primary(isRunning: false, isPaused: true, hasJob: false, processed: true), .load)
        // Incognito's Stop keeps the job on the host: still Start.
        XCTAssertEqual(RunControl.primary(isRunning: false, isPaused: true, hasJob: true, processed: false), .start)
    }

    func testWhileTheHostWorksItPauses() {
        XCTAssertEqual(RunControl.primary(isRunning: true, isPaused: false, hasJob: true, processed: true), .pause)
        // Started, the video not found yet.
        XCTAssertEqual(RunControl.primary(isRunning: true, isPaused: false, hasJob: false, processed: false), .pause)
    }

    func testHeldItResumes() {
        XCTAssertEqual(RunControl.primary(isRunning: true, isPaused: true, hasJob: true, processed: true), .resume)
    }

    func testHeldWithNoJobItStartsAgain() {
        XCTAssertEqual(RunControl.primary(isRunning: true, isPaused: true, hasJob: false, processed: false), .start)
        XCTAssertEqual(RunControl.primary(isRunning: true, isPaused: true, hasJob: false, processed: true), .load)
    }

    func testPausedIsSaidFirstInTheRunningList() {
        XCTAssertEqual(RunningStatus.pausedLabel, "Paused")
        XCTAssertEqual(RunControl.pause.symbol, "pause.fill")
        XCTAssertEqual(RunControl.resume.title, "Resume")
    }
}

/// The buttons in a real window: Pause with Stop beside it, each clicked
/// with the pointer moved there first.
@MainActor
final class RunButtonsTests: XCTestCase {
    private var window: NSWindow!
    private var pressed: [String] = []

    private static let size = CGSize(width: 560, height: 56)

    override func tearDown() async throws {
        window?.close()
        window = nil
    }

    func testPauseAndStopAreTwoButtons() throws {
        show(.pause, stop: true, running: ["Audio download", "k2 captioning"])
        snapshot("run-buttons-running")
        try click(atX: Self.size.width / 2 - 30)
        XCTAssertEqual(pressed, ["primary"], "the big button pauses")
        try click(atX: stopX)
        XCTAssertEqual(pressed, ["primary", "stop"], "the small one beside it stops")
    }

    func testPausedShowsResumeAndKeepsStop() throws {
        show(.resume, stop: true, running: ["Audio download"], paused: true)
        snapshot("run-buttons-paused")
        try click(atX: stopX)
        XCTAssertEqual(pressed, ["stop"])
        try click(atX: Self.size.width / 2 - 30)
        XCTAssertEqual(pressed, ["stop", "primary"])
    }

    func testBeforeASessionThereIsNoStop() throws {
        show(.start, stop: false, running: [])
        snapshot("run-buttons-idle")
        let withStop = NSHostingView(rootView: RunButtons(control: .pause, showsStop: true) {} onStop: {}).fittingSize
        let without = NSHostingView(rootView: RunButtons(control: .start, showsStop: false) {} onStop: {}).fittingSize
        XCTAssertGreaterThan(withStop.width, without.width + 20, "Stop takes room only while a session is up")
    }

    /// The middle of Stop, at the right end of the buttons.
    private var stopX: CGFloat { buttonsFrame.maxX - 16 }

    /// Where the buttons sit in the row: in the middle third.
    private var buttonsFrame: CGRect {
        let width = Self.size.width
        let side = (width - Self.buttonsWidth) / 2
        return CGRect(x: side, y: 0, width: Self.buttonsWidth, height: Self.size.height)
    }

    private static let buttonsWidth: CGFloat = 240

    private func show(_ control: RunControl, stop: Bool, running: [String], paused: Bool = false) {
        pressed = []
        window = TestScreen.window(size: Self.size)
        window.contentView = NSHostingView(
            rootView: HStack(spacing: 12) {
                Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                RunButtons(control: control, showsStop: stop) { [unowned self] in
                    pressed.append("primary")
                } onStop: { [unowned self] in
                    pressed.append("stop")
                }
                .frame(width: Self.buttonsWidth)
                RunningStatus(items: running, paused: paused)
            }
            .padding(.horizontal, 8)
            .frame(width: Self.size.width, height: Self.size.height)
            .background(Color.black)
            .preferredColorScheme(.dark)
        )
        window.makeKeyAndOrderFront(nil)
        pump()
    }

    private func click(atX x: CGFloat) throws {
        let point = NSPoint(x: x, y: Self.size.height / 2)
        for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .mouseMoved ? 0 : 1
            )), atStart: false)
        }
        pump()
    }

    private func pump() {
        while let event = NSApp.nextEvent(
            matching: .any, until: Date().addingTimeInterval(0.3), inMode: .default, dequeue: true
        ) {
            NSApp.sendEvent(event)
        }
    }

    private func snapshot(_ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"], let view = window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }
}
