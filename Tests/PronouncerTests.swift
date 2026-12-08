import AVFoundation
import SwiftUI
import XCTest
@testable import LiveTrans

/// A jisho.org entry's speaker button: the recording where jisho.org has
/// one, the system's voice reading the kana where it hasn't. Nothing is
/// fetched or heard here: what would be played is caught.
@MainActor
final class PronouncerTests: XCTestCase {
    private var started: [Data] = []
    private var spoken: [String] = []
    private var fetched: [URL] = []

    private func pronouncer(recording: Data?, speech: Data?, plays: Bool = true) -> Pronouncer {
        let pronouncer = Pronouncer()
        stub(pronouncer, recording: recording, speech: speech, plays: plays)
        return pronouncer
    }

    private func stub(_ pronouncer: Pronouncer, recording: Data?, speech: Data?, plays: Bool = true) {
        pronouncer.fetch = { [weak self] url in
            await MainActor.run { self?.fetched.append(url) }
            guard let recording else { throw URLError(.notConnectedToInternet) }
            return recording
        }
        pronouncer.synthesize = { [weak self] text in
            await MainActor.run { self?.spoken.append(text) }
            return speech
        }
        pronouncer.start = { [weak self] _, data, _ in
            self?.started.append(data)
            return plays
        }
    }

    private func settle(_ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(done())
    }

    private let recorded = DictionaryEntry(
        id: 0, headword: "辛い", reading: "からい", audio: URL(string: "https://cdn.example/audio/aa11.mp3")
    )
    private let unrecorded = DictionaryEntry(id: 1, headword: "辛味", reading: "からみ")

    func testTheRecordingIsPlayedWhereThereIsOne() async throws {
        let pronouncer = pronouncer(recording: Data("mp3".utf8), speech: Data("voice".utf8))
        pronouncer.play(recorded)
        XCTAssertTrue(pronouncer.isPlaying(recorded), "from the click, while it is fetched")
        XCTAssertFalse(pronouncer.isPlaying(unrecorded))
        try await settle { !started.isEmpty }
        XCTAssertEqual(started, [Data("mp3".utf8)])
        XCTAssertEqual(fetched, [recorded.audio])
        XCTAssertEqual(spoken, [])
        XCTAssertTrue(pronouncer.isPlaying(recorded))
        pronouncer.finished()
        XCTAssertNil(pronouncer.playing)
    }

    func testTheVoiceReadsTheKanaOfAWordWithNoRecording() async throws {
        let pronouncer = pronouncer(recording: nil, speech: Data("voice".utf8))
        pronouncer.play(unrecorded)
        try await settle { !started.isEmpty }
        XCTAssertEqual(fetched, [])
        XCTAssertEqual(spoken, ["からみ"], "the reading: the kanji may be read as another word")
        XCTAssertEqual(started, [Data("voice".utf8)])

        // A word in kana only has no other reading to say.
        XCTAssertEqual(DictionaryEntry(id: 2, headword: "からい", reading: "").spoken, "からい")
    }

    func testTheVoiceStandsInForARecordingThatCantBeHad() async throws {
        let pronouncer = pronouncer(recording: nil, speech: Data("voice".utf8))
        pronouncer.play(recorded)
        try await settle { !started.isEmpty }
        XCTAssertEqual(fetched, [recorded.audio])
        XCTAssertEqual(spoken, ["からい"])
        XCTAssertEqual(started, [Data("voice".utf8)])
    }

    func testNothingStaysLitWhenNothingCanBePlayed() async throws {
        let pronouncer = pronouncer(recording: Data("not audio".utf8), speech: nil, plays: false)
        pronouncer.play(recorded)
        try await settle { pronouncer.playing == nil }
        XCTAssertEqual(started, [Data("not audio".utf8)])
        XCTAssertEqual(spoken, ["からい"])
    }

    func testAnotherWordTakesOver() async throws {
        let pronouncer = pronouncer(recording: Data("mp3".utf8), speech: Data("voice".utf8))
        pronouncer.play(recorded)
        pronouncer.play(unrecorded)
        XCTAssertTrue(pronouncer.isPlaying(unrecorded))
        try await settle { !started.isEmpty }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(started, [Data("voice".utf8)], "the first word is not heard after the second")
        XCTAssertTrue(pronouncer.isPlaying(unrecorded))
    }

    func testSpeechIsAWAVFileThePlayerTakes() throws {
        let samples: [Int16] = (0..<2205).map { Int16(sin(Double($0) / 10) * 8000) }
        let data = Pronouncer.wav(samples, sampleRate: 22050)
        let clip = try WAVClip(data: data)
        XCTAssertEqual(clip.sampleRate, 22050)
        XCTAssertEqual(clip.samples.count, 2205)
        XCTAssertEqual(try AVAudioPlayer(data: data).duration, 0.1, accuracy: 0.001)
    }

    func testTheSystemsJapaneseVoiceGivesSamples() async throws {
        try XCTSkipIf(AVSpeechSynthesisVoice(language: "ja-JP") == nil, "no Japanese voice here")
        let speech = await Pronouncer.speech("からい")
        let data = try XCTUnwrap(speech)
        XCTAssertGreaterThan(try WAVClip(data: data).seconds, 0.2)
    }

    /// The button in the entry, clicked where it is drawn: beside the
    /// headword of a jisho.org entry, and of no other.
    func testTheSpeakerBesideAJishoHeadwordPlaysIt() async throws {
        let shared = Pronouncer.shared
        let (fetch, synthesize, start) = (shared.fetch, shared.synthesize, shared.start)
        defer {
            shared.stop()
            (shared.fetch, shared.synthesize, shared.start) = (fetch, synthesize, start)
        }
        stub(shared, recording: Data("mp3".utf8), speech: Data("voice".utf8))

        for source in [Lookup.Source.jisho, .llm] {
            started = []
            let lookup = Lookup(id: 0, text: "辛い", source: source, entries: [recorded])
            let view = LookupView(lookup: lookup, fontSize: 15, isLoading: false)
                .padding()
                .frame(width: SidePanelView.minWidth)
                .fixedSize(horizontal: false, vertical: true)
                .background(Color.black)
                .preferredColorScheme(.dark)
            let hosting = NSHostingView(rootView: view)
            let window = TestScreen.window(size: hosting.fittingSize)
            window.contentView = hosting
            window.orderFrontRegardless()
            defer { window.close() }

            func textViews(in view: NSView) -> [NSTextView] {
                ((view as? NSTextView).map { [$0] } ?? []) + view.subviews.flatMap(textViews)
            }
            let headword = try XCTUnwrap(TestScreen.wait {
                textViews(in: hosting).first { $0.string == "辛い" && $0.frame.height > 20 }
            })
            let frame = headword.convert(headword.bounds, to: nil)
            // 8 pt past the headword, in the button's 24 pt, above its lift.
            let point = NSPoint(x: frame.maxX + 20, y: frame.minY + 16)
            for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: 1
                ))
                NSApp.postEvent(event, atStart: false)
                while let next = NSApp.nextEvent(
                    matching: .any, until: Date().addingTimeInterval(0.1), inMode: .default, dequeue: true
                ) {
                    NSApp.sendEvent(next)
                }
            }
            if source == .jisho {
                try await settle { !started.isEmpty }
                XCTAssertEqual(started, [Data("mp3".utf8)])
                XCTAssertTrue(shared.isPlaying(recorded))
                if let dir = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"],
                   let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
                    try await Task.sleep(nanoseconds: 200_000_000)
                    hosting.cacheDisplay(in: hosting.bounds, to: rep)
                    try rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: "\(dir)/lookup-jisho-playing.png"))
                }
                shared.stop()
            } else {
                try await Task.sleep(nanoseconds: 200_000_000)
                XCTAssertEqual(started, [], "an entry the LLM wrote has no button")
            }
        }
    }
}
