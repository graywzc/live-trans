import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import LiveTrans

/// What ⌘V in the analysis panel takes as pictures. A pasteboard of the
/// test's own: the general one is the user's clipboard.
final class ImagePasteTests: XCTestCase {
    private var pasteboard: NSPasteboard!

    override func setUp() {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("ImagePasteTests-\(UUID().uuidString)"))
        pasteboard.clearContents()
    }

    override func tearDown() {
        pasteboard.releaseGlobally()
    }

    private func image(width: Int, height: Int) -> NSImage {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        let image = NSImage(size: NSSize(width: width, height: height))
        image.addRepresentation(rep)
        return image
    }

    func testAScreenshotIsBroughtDownToJPEG() throws {
        pasteboard.writeObjects([image(width: 3200, height: 1000)])
        let images = ImagePaste.images(from: pasteboard)
        XCTAssertEqual(images.count, 1)
        let pasted = try XCTUnwrap(images.first)
        XCTAssertEqual([pasted.width, pasted.height], [1600, 500])
        XCTAssertEqual(Array(pasted.jpeg.prefix(3)), [0xFF, 0xD8, 0xFF])
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: pasted.jpeg))
        XCTAssertEqual([decoded.pixelsWide, decoded.pixelsHigh], [1600, 500])
    }

    func testASmallPictureKeepsItsSize() {
        pasteboard.writeObjects([image(width: 40, height: 30)])
        XCTAssertEqual(ImagePaste.images(from: pasteboard).map { [$0.width, $0.height] }, [[40, 30]])
    }

    func testTextIsLeftToTheField() {
        pasteboard.writeObjects([image(width: 40, height: 30), "テキスト" as NSString])
        XCTAssertTrue(ImagePaste.images(from: pasteboard).isEmpty)
        pasteboard.clearContents()
        pasteboard.writeObjects(["テキスト" as NSString])
        XCTAssertTrue(ImagePaste.images(from: pasteboard).isEmpty)
    }

    func testImageFilesCopiedInFinderAreTheFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = directory.appending(path: "picture.png")
        let rep = try XCTUnwrap(image(width: 64, height: 48).representations.first as? NSBitmapImageRep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: png)
        let text = directory.appending(path: "notes.txt")
        try Data("メモ".utf8).write(to: text)

        // Finder puts the name beside the file, as text.
        pasteboard.writeObjects([png as NSURL, "picture.png" as NSString])
        XCTAssertEqual(ImagePaste.images(from: pasteboard).map { [$0.width, $0.height] }, [[64, 48]])

        pasteboard.clearContents()
        pasteboard.writeObjects([text as NSURL, "notes.txt" as NSString])
        XCTAssertTrue(ImagePaste.images(from: pasteboard).isEmpty)
    }
}

/// ⌘V in the panel, through the window's own event loop, with a test
/// pasteboard in place of the clipboard; pictures written to SNAPSHOT_DIR.
@MainActor
final class AnalysisImagePasteTests: XCTestCase {
    func testCommandVAddsThePictureAndItGoesWithTheQuestion() throws {
        let analyzer = SentenceAnalyzer(makeClient: { nil })
        let hosting = NSHostingView(
            rootView: AnalysisView()
                .environment(analyzer)
                .frame(width: SidePanelView.minWidth, height: 460)
                .background(Color.black)
                .preferredColorScheme(.dark)
        )
        let window = TestScreen.window(width: SidePanelView.minWidth, height: 460)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        func catcher(in view: NSView) -> ImagePasteCatcher? {
            (view as? ImagePasteCatcher) ?? view.subviews.lazy.compactMap(catcher).first
        }
        let found = try XCTUnwrap(TestScreen.wait { catcher(in: hosting) })
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("AnalysisImagePasteTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        found.pasteboard = pasteboard

        func commandV() {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "v", charactersIgnoringModifiers: "v",
                isARepeat: false, keyCode: 9
            )!
            NSApp.postEvent(event, atStart: false)
            _ = TestScreen.wait(seconds: 0.3) { () -> Bool? in nil }
        }

        // Text is the field's.
        pasteboard.clearContents()
        pasteboard.writeObjects(["テキスト" as NSString])
        commandV()
        XCTAssertTrue(analyzer.draftImages.isEmpty)

        pasteboard.clearContents()
        pasteboard.writeObjects([Self.picture(width: 800, height: 450)])
        commandV()
        // In pixels: twice the points on a Retina display.
        XCTAssertEqual(analyzer.draftImages.count, 1)
        XCTAssertEqual(analyzer.draftImages.map { $0.width * 9 - $0.height * 16 }, [0])
        _ = TestScreen.wait(seconds: 0.3) { () -> Bool? in nil }
        snapshot(hosting, "analysis-paste-draft")

        analyzer.ask("", images: analyzer.draftImages)
        analyzer.draftImages = []
        XCTAssertEqual(analyzer.followUps.first?.images.count, 1)
        _ = TestScreen.wait(seconds: 0.3) { () -> Bool? in nil }
        snapshot(hosting, "analysis-paste-thread")
    }

    /// Bands of colour, so that the thumbnail shows which way up it is.
    private static func picture(width: Int, height: Int) -> NSImage {
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        NSColor.systemTeal.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSColor.systemOrange.setFill()
        NSRect(x: 0, y: 0, width: width, height: height / 3).fill()
        image.unlockFocus()
        return image
    }

    private func snapshot(_ view: NSView, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"],
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }
}
