import XCTest
@testable import LiveTrans

final class VoiceActivityDetectorTests: XCTestCase {
    private func frame(amplitude: Int16) -> Data {
        // A square wave: its RMS is exactly the amplitude.
        var data = Data(capacity: AudioFormat.frameBytes)
        for index in 0..<AudioFormat.frameSamples {
            var sample = index % 2 == 0 ? amplitude : -amplitude
            withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
        }
        return data
    }

    func testRMS() {
        XCTAssertEqual(VoiceActivityDetector.rms(frame(amplitude: 1000)), 1000, accuracy: 0.5)
        XCTAssertEqual(VoiceActivityDetector.rms(Data()), 0)
    }

    func testSpeechStandsOutFromRoomNoise() {
        var vad = VoiceActivityDetector()
        for _ in 0..<100 {
            XCTAssertFalse(vad.isSpeech(frame(amplitude: 150)))
        }
        XCTAssertTrue(vad.isSpeech(frame(amplitude: 1500)))
        // Noise a little above the floor is still noise.
        XCTAssertFalse(vad.isSpeech(frame(amplitude: 250)))
    }

    func testQuietRoomStillNeedsMinimumLevel() {
        var vad = VoiceActivityDetector()
        for _ in 0..<100 {
            _ = vad.isSpeech(frame(amplitude: 2))
        }
        XCTAssertFalse(vad.isSpeech(frame(amplitude: 30)))
    }

    func testFloorAdaptsWhenNoiseRises() {
        var vad = VoiceActivityDetector()
        for _ in 0..<100 {
            _ = vad.isSpeech(frame(amplitude: 100))
        }
        // A fan switches on: loud enough to trip the VAD at first ...
        XCTAssertTrue(vad.isSpeech(frame(amplitude: 400)))
        // ... but after a minute it has become the new floor.
        for _ in 0..<AudioFormat.frameCount(seconds: 60) {
            _ = vad.isSpeech(frame(amplitude: 400))
        }
        XCTAssertFalse(vad.isSpeech(frame(amplitude: 400)))
    }

    /// The soft end of a sentence is too quiet to open an utterance, but must
    /// not read as the speaker having stopped.
    func testQuieterSpeechCountsOnceAnUtteranceIsOpen() {
        var vad = VoiceActivityDetector()
        for _ in 0..<100 {
            _ = vad.isSpeech(frame(amplitude: 100))
        }
        XCTAssertFalse(vad.isSpeech(frame(amplitude: 250)))
        XCTAssertTrue(vad.isSpeech(frame(amplitude: 250), inUtterance: true))
        // The background itself never does, however sensitive the setting.
        vad.speechRatio = 1.8
        XCTAssertFalse(vad.isSpeech(frame(amplitude: 120), inUtterance: true))
    }

    /// Over a music bed nothing dips below the floor, so a floor that rose
    /// through a sentence would make the next one harder to hear.
    func testTalkingDoesNotRaiseTheFloor() {
        var vad = VoiceActivityDetector()
        for _ in 0..<100 {
            _ = vad.isSpeech(frame(amplitude: 100))
        }
        let before = vad.threshold
        for _ in 0..<AudioFormat.frameCount(seconds: 4) {
            XCTAssertTrue(vad.isSpeech(frame(amplitude: 1500), inUtterance: true))
        }
        XCTAssertEqual(vad.threshold, before)
    }
}

final class FuriganaTests: XCTestCase {
    func testReadingGoesOverKanjiOnly() {
        let tokens = Furigana.annotate("食べる")
        XCTAssertEqual(tokens, [
            RubyToken(base: "食", reading: "た"),
            RubyToken(base: "べる", continuesWord: true),
        ])
    }

    func testKanaHasNoReading() {
        XCTAssertTrue(Furigana.annotate("ありがとう テレビ").allSatisfy { $0.reading == nil })
    }

    func testTextIsPreservedIncludingPunctuation() {
        let text = "お兄ちゃん、学校に遅れるよ! OK?"
        let tokens = Furigana.annotate(text)
        XCTAssertEqual(tokens.map(\.base).joined(), text)
        XCTAssertTrue(tokens.contains(RubyToken(base: "、", gluesToPrevious: true)))
        XCTAssertTrue(tokens.contains(RubyToken(base: "学校", reading: "がっこう")))
    }

    func testEmptyText() {
        XCTAssertEqual(Furigana.annotate(""), [])
    }
}

final class ASRClientTests: XCTestCase {
    func testDecodesSentenceLines() throws {
        let json = #"{"ja":"こんにちは元気","en":"Hello. How are you?","lines":[{"ja":"こんにちは","en":"Hello."},{"ja":"元気","en":"How are you?"}],"rtf":0.05}"#
        let result = try ASRClient.decodeTranscription(Data(json.utf8), statusCode: 200)
        XCTAssertEqual(result.japanese, "こんにちは元気")
        XCTAssertEqual(result.lines, [
            CaptionPair(ja: "こんにちは", en: "Hello."),
            CaptionPair(ja: "元気", en: "How are you?"),
        ])
    }

    func testDecodesServerWithoutSentenceSplitting() throws {
        let json = #"{"ja":"こんにちは","en":"Hello."}"#
        let result = try ASRClient.decodeTranscription(Data(json.utf8), statusCode: 200)
        XCTAssertEqual(result.lines, [CaptionPair(ja: "こんにちは", en: "Hello.")])
    }

    func testPartialResponseHasNoTranslation() throws {
        let json = #"{"ja":"こんにちは","en":"","lines":[{"ja":"こんにちは","en":""}]}"#
        let result = try ASRClient.decodeTranscription(Data(json.utf8), statusCode: 200)
        XCTAssertEqual(result.japanese, "こんにちは")
    }

    func testServerErrorThrows() {
        let json = #"{"error":"RuntimeError: CUDA out of memory"}"#
        XCTAssertThrowsError(try ASRClient.decodeTranscription(Data(json.utf8), statusCode: 500)) { error in
            XCTAssertTrue(error.localizedDescription.contains("CUDA out of memory"))
        }
    }

    func testGarbageThrows() {
        XCTAssertThrowsError(try ASRClient.decodeTranscription(Data("<html>".utf8), statusCode: 502))
    }
}

/// Records the paths asked of a made-up host and answers each with `{}`.
private final class RecordingHost: URLProtocol {
    private static let lock = NSLock()
    private static var _asked: [String] = []

    static var asked: [String] {
        get { lock.withLock { _asked } }
        set { lock.withLock { _asked = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        Self.asked = Self.asked + ["\(request.httpMethod ?? "GET") \(url.path)"]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class ServerSessionTests: XCTestCase {
    /// A server found up when the session began (left by the app when it
    /// last went without a word, say) is shut down with the session all
    /// the same: nothing stays at work on the host once the app stops.
    func testAServerFoundUpIsShutDownWhenTheSessionStops() async {
        RecordingHost.asked = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecordingHost.self]
        var client = ASRClient(baseURL: URL(string: "http://gpubox.invalid:8770")!)
        client.session = URLSession(configuration: configuration)
        let session = ServerSession(config: ServerConfig(
            sshHost: "gpubox", port: 8770, remoteDir: "~/livetrans",
            remotePython: "~/venvs/livetrans/bin/python", idleTimeout: 90
        ))
        await session.adopt(client)
        await session.stop()
        XCTAssertEqual(RecordingHost.asked, ["POST /shutdown"])
        // Stopped again, as a quit after Stop: nothing more to ask.
        await session.stop()
        XCTAssertEqual(RecordingHost.asked, ["POST /shutdown"])
    }

    /// Three heartbeats missed and the server stops by itself.
    func testTheIdleTimeoutIsThreeHeartbeats() {
        AppSettings.registerDefaults()
        XCTAssertEqual(UserDefaults.standard.integer(forKey: AppSettings.idleTimeout), 90)
    }
}

final class ServerConfigTests: XCTestCase {
    func testLaunchCommandDetachesServer() {
        let config = ServerConfig(
            sshHost: "gpubox", port: 8770, remoteDir: "~/livetrans",
            remotePython: "~/venvs/livetrans/bin/python", idleTimeout: 180
        )
        XCTAssertEqual(
            config.launchCommand,
            "cd ~/livetrans && setsid nohup ~/venvs/livetrans/bin/python asr_server.py "
                + "--host 0.0.0.0 --port 8770 --idle-timeout 180 "
                + "< /dev/null > ~/livetrans/server.log 2>&1 & disown; echo started"
        )
    }

    /// Chinese is asked for; English, the server's default, is left unsaid
    /// so a server from before the option still starts.
    func testLaunchCommandNamesAChineseTarget() {
        var config = ServerConfig(
            sshHost: "gpubox", port: 8770, remoteDir: "~/livetrans",
            remotePython: "~/venvs/livetrans/bin/python", idleTimeout: 180
        )
        XCTAssertFalse(config.launchCommand.contains("--target"))
        config.target = .chinese
        XCTAssertTrue(config.launchCommand.contains("--idle-timeout 180 --target zh < /dev/null"), config.launchCommand)
        // In production, no log, and the last one gone.
        config.keepsLog = false
        XCTAssertTrue(config.launchCommand.hasPrefix("cd ~/livetrans && rm -f server.log && setsid nohup"), config.launchCommand)
        XCTAssertTrue(config.launchCommand.contains("< /dev/null > /dev/null 2>&1 &"), config.launchCommand)
        let old = try? JSONDecoder().decode(ServerHealth.self, from: Data(#"{"status":"ok"}"#.utf8))
        XCTAssertEqual(old?.translatesInto, .english, "a server that doesn't say translates into English")
        let chinese = try? JSONDecoder().decode(ServerHealth.self, from: Data(#"{"status":"ok","target":"zh"}"#.utf8))
        XCTAssertEqual(chinese?.translatesInto, .chinese)
    }

    /// Forgetting kept videos runs the server's own command over ssh, the
    /// page quoted for the shell whatever it holds.
    func testForgetCommandQuotesThePage() {
        let config = ServerConfig(
            sshHost: "gpubox", port: 8770, remoteDir: "~/livetrans",
            remotePython: "~/venvs/livetrans/bin/python", idleTimeout: 180
        )
        XCTAssertEqual(
            KeptVideos.forgetCommand(config: config, page: nil),
            "cd ~/livetrans && ~/venvs/livetrans/bin/python asr_server.py --forget-cache"
        )
        XCTAssertEqual(
            KeptVideos.forgetCommand(config: config, page: "https://example.com/v?a=1&b='x'"),
            "cd ~/livetrans && ~/venvs/livetrans/bin/python asr_server.py --forget-cache --page "
                + #"'https://example.com/v?a=1&b='\''x'\'''"#
        )
        XCTAssertEqual(KeptVideos.cleared(from: "a warning\n{\"cleared\": 2}\n"), 2)
        XCTAssertNil(KeptVideos.cleared(from: "Traceback"))
    }
}

final class FrameChunkerTests: XCTestCase {
    func testCutsArbitraryChunksIntoWholeFrames() {
        var chunker = FrameChunker()
        // Capture buffers arrive in sizes unrelated to the frame size.
        let stream = Data((0..<2500).map { UInt8($0 % 251) })
        var frames: [Data] = []
        for start in stride(from: 0, to: stream.count, by: 341) {
            frames += chunker.push(stream.subdata(in: start..<min(start + 341, stream.count)))
        }
        XCTAssertEqual(frames.count, 2500 / AudioFormat.frameBytes)
        XCTAssertTrue(frames.allSatisfy { $0.count == AudioFormat.frameBytes && $0.startIndex == 0 })
        // Nothing dropped, duplicated or reordered.
        XCTAssertEqual(frames.reduce(Data(), +), stream.prefix(frames.count * AudioFormat.frameBytes))
    }
}

final class OutputRouterTests: XCTestCase {
    private let aggregates = [
        OutputRouter.Aggregate(uid: "multi-speaker", subDeviceUIDs: ["speaker", "blackhole"]),
        OutputRouter.Aggregate(uid: "multi-airpods-a", subDeviceUIDs: ["airpods-a", "blackhole"]),
        OutputRouter.Aggregate(uid: "multi-airpods-b", subDeviceUIDs: ["airpods-b", "blackhole"]),
        OutputRouter.Aggregate(uid: "unrelated", subDeviceUIDs: ["speaker", "hdmi"]),
    ]

    private func route(_ output: String, capture: String = "blackhole") -> String? {
        OutputRouter.route(output: output, capture: capture, aggregates: aggregates)
    }

    func testTheOutputTakenAwayThreeTimesInTenSecondsIsAFight() {
        let now = Date()
        let times = [now.addingTimeInterval(-6), now.addingTimeInterval(-3), now]
        XCTAssertTrue(OutputRouter.isFight(times, now: now))
        // Twice, or three times spread over more than the window: a choice.
        XCTAssertFalse(OutputRouter.isFight(Array(times.suffix(2)), now: now))
        XCTAssertFalse(OutputRouter.isFight([now.addingTimeInterval(-25), now.addingTimeInterval(-12), now], now: now))
    }

    func testPicksTheMultiOutputContainingTheCurrentOutput() {
        XCTAssertEqual(route("airpods-a"), "multi-airpods-a")
        XCTAssertEqual(route("airpods-b"), "multi-airpods-b")
        XCTAssertEqual(route("speaker"), "multi-speaker")
    }

    func testLeavesOutputAloneWhenAlreadyRouted() {
        XCTAssertNil(route("multi-airpods-b"))
    }

    func testLeavesOutputAloneWithoutASuitableDevice() {
        XCTAssertNil(route("hdmi"))
        // Capturing a microphone: no output device feeds it.
        XCTAssertNil(route("speaker", capture: "microphone"))
        XCTAssertNil(OutputRouter.route(output: "speaker", capture: "blackhole", aggregates: []))
    }

    func testAnAggregateWithoutTheCaptureDeviceIsNotAlreadyRouted() {
        // Sitting on some other aggregate is not "already routed"; and since no
        // aggregate contains both it and BlackHole, there is nothing to pick.
        XCTAssertNil(route("unrelated"))
    }
}

final class AppVersionTests: XCTestCase {
    func testReleaseShowsPlainVersion() {
        XCTAssertEqual(AppVersion.format(version: "0.1.2", isDebug: false), "v0.1.2")
    }

    func testLocalBuildIsMarked() {
        XCTAssertEqual(AppVersion.format(version: "0.1.0", isDebug: true), "v0.1.0 dev")
    }

    func testMissingVersion() {
        XCTAssertEqual(AppVersion.format(version: nil, isDebug: false), "v?")
    }
}

final class AudioInputDeviceTests: XCTestCase {
    private let devices = [
        AudioInputDevice(id: "a", name: "AirPods"),
        AudioInputDevice(id: "b2", name: "BlackHole 16ch"),
        AudioInputDevice(id: "b1", name: "BlackHole 2ch"),
    ]

    func testFragmentFindsTheDevice() {
        XCTAssertEqual(AudioInputDevice.match("blackhole", in: devices)?.id, "b2")
    }

    func testExactNameBeatsAnEarlierPartialMatch() {
        XCTAssertEqual(AudioInputDevice.match("BlackHole 2ch", in: devices)?.id, "b1")
    }

    func testNoMatch() {
        XCTAssertNil(AudioInputDevice.match("USB Mic", in: devices))
        XCTAssertNil(AudioInputDevice.match("", in: devices))
    }
}

final class TranscribeRequestTests: XCTestCase {
    private let base = URL(string: "http://gpu:8765")!

    func testLiveRequestHasNoPrompt() {
        let request = ASRClient.transcribeRequest(baseURL: base, beamSize: 5, translate: true, prompt: nil)
        XCTAssertEqual(request.url?.absoluteString, "http://gpu:8765/transcribe?beam_size=5&translate=1")
        XCTAssertEqual(request.httpMethod, "POST")
    }

    func testPromptTravelsInTheQuery() {
        let request = ASRClient.transcribeRequest(
            baseURL: base, beamSize: 10, translate: true, prompt: "昨日は雨&風+雪"
        )
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "prompt" }?.value, "昨日は雨&風+雪")
        XCTAssertEqual(items.first { $0.name == "beam_size" }?.value, "10")
        // A query parser reads a bare "+" as a space.
        XCTAssertFalse(request.url!.absoluteString.contains("+"))
    }

    func testEmptyPromptIsLeftOut() {
        let request = ASRClient.transcribeRequest(baseURL: base, beamSize: 5, translate: false, prompt: "")
        XCTAssertEqual(request.url?.absoluteString, "http://gpu:8765/transcribe?beam_size=5&translate=0")
    }
}

final class ReplayGateTests: XCTestCase {
    func testDecodesWhereASentenceSits() throws {
        let json = #"{"ja":"ab","lines":[{"ja":"a","en":"A","start":0.3,"end":1.2},{"ja":"b","en":"B"}]}"#
        let result = try ASRClient.decodeTranscription(Data(json.utf8), statusCode: 200)
        XCTAssertEqual(result.lines[0].start, 0.3)
        XCTAssertEqual(result.lines[0].end, 1.2)
        XCTAssertNil(result.lines[1].start)
    }

    func testGivingBackTheContextIsNotHearing() {
        XCTAssertTrue(CaptionEngine.isEcho("お知らせ", of: "今日は、雨が降ったお知らせ"))
        XCTAssertTrue(CaptionEngine.isEcho("お知らせ。", of: "お知らせ"))
        XCTAssertFalse(CaptionEngine.isEcho("お知らせをします", of: "お知らせ"))
        XCTAssertFalse(CaptionEngine.isEcho("お知らせ", of: ""))
    }

    func testACorrectionKeepsMostOfTheOriginal() {
        // A kanji heard differently.
        XCTAssertGreaterThan(CaptionEngine.resemblance(of: "橋を渡った", to: "端を渡った"), 0.7)
        // Punctuation is neither here nor there.
        XCTAssertEqual(CaptionEngine.resemblance(of: "はい、そうです。", to: "はいそうです"), 1)
        // A different sentence altogether.
        XCTAssertLessThan(
            CaptionEngine.resemblance(of: "ご視聴ありがとうございました", to: "今日は雨が降った"),
            CaptionEngine.replayMinimumResemblance
        )
        XCTAssertEqual(CaptionEngine.resemblance(of: "お知らせ", to: "今日は雨が降った"), 0)
    }
}

final class RehearingMergeTests: XCTestCase {
    private func caption(_ id: Int, _ text: String, _ from: Double, _ to: Double, url: String = "u") -> Caption {
        var moment = VideoMoment(tabID: 1, url: url, seconds: from)
        moment.end = to
        return Caption(id: id, japanese: text, ruby: [], english: "", moment: moment)
    }
    private let existing: [Caption] = [
        Caption(id: 0, japanese: "駅まで歩いたのに", ruby: [], english: "", moment: {
            var m = VideoMoment(tabID: 1, url: "u", seconds: 437); m.end = 440; return m }()),
        Caption(id: 1, japanese: "みなさん", ruby: [], english: "", moment: {
            var m = VideoMoment(tabID: 1, url: "u", seconds: 441); m.end = 442; return m }()),
        Caption(id: 2, japanese: "やっぱり今日休みなのかな", ruby: [], english: "", moment: {
            var m = VideoMoment(tabID: 1, url: "u", seconds: 444); m.end = 446; return m }()),
    ]

    func testALiveLineGoesLast() {
        let merged = CaptionEngine.merge([caption(9, "変な天気", 446.5, 448)], into: existing, prompt: "")
        XCTAssertEqual(merged.map(\.id), [0, 1, 2, 9])
    }

    /// Space after a replay: the video plays on over captioned ground, and
    /// what is heard corrects the captions rather than repeating them.
    func testHeardAgainTakesTheCaptionsPlace() {
        let merged = CaptionEngine.merge([caption(9, "みなさん!", 441.1, 441.9)], into: existing, prompt: "")
        XCTAssertEqual(merged.map(\.japanese), ["駅まで歩いたのに", "みなさん!", "やっぱり今日休みなのかな"])
        XCTAssertEqual(merged[1].id, 9)
    }

    func testOneLineCanTakeTwoCaptionsAndTwoLinesOne() {
        let one = CaptionEngine.merge(
            [caption(9, "駅まで歩いたのにみなさん", 437, 442)], into: existing, prompt: "")
        XCTAssertEqual(one.map(\.japanese), ["駅まで歩いたのにみなさん", "やっぱり今日休みなのかな"])
        let two = CaptionEngine.merge(
            [caption(8, "やっぱり", 444, 445), caption(9, "今日休みなのかな", 445, 446)], into: existing, prompt: "")
        XCTAssertEqual(two.map(\.japanese), ["駅まで歩いたのに", "みなさん", "やっぱり", "今日休みなのかな"])
    }

    func testAFragmentInsideACaptionIsDropped() {
        let merged = CaptionEngine.merge([caption(9, "なのかな", 445.4, 446)], into: existing, prompt: "")
        XCTAssertEqual(merged.map(\.id), [0, 1, 2])
    }

    func testTheContextGivenBackOrSomethingElseKeepsTheCaption() {
        let echo = CaptionEngine.merge([caption(9, "駅まで歩いたのに", 441, 442)], into: existing, prompt: "駅まで歩いたのに")
        XCTAssertEqual(echo.map(\.id), [0, 1, 2])
        let other = CaptionEngine.merge([caption(9, "ご視聴ありがとうございました", 441.2, 441.9)], into: existing, prompt: "")
        XCTAssertEqual(other.map(\.id), [0, 1, 2])
    }

    /// A caption wrong from the start resembles nothing it should have
    /// been: heard over the whole of its stretch, what was heard wins.
    func testHeardOverTheWholeCaptionTakesItsPlaceHoweverDifferent() {
        let merged = CaptionEngine.merge([caption(9, "ではまた明日", 441, 442)], into: existing, prompt: "")
        XCTAssertEqual(merged.map(\.japanese), ["駅まで歩いたのに", "ではまた明日", "やっぱり今日休みなのかな"])
        let echo = CaptionEngine.merge([caption(9, "ではまた明日", 441, 442)], into: existing, prompt: "ではまた明日")
        XCTAssertEqual(echo.map(\.id), [0, 1, 2])
    }

    /// Two halves of one sentence, each captioned as the whole: heard
    /// together they come back as one line over both, and replace both.
    func testOneLineHeardOverTwoWrongHalvesReplacesBoth() {
        let halves = [caption(3, "よし決定", 434, 437), caption(4, "よし決定", 437, 440)]
        let merged = CaptionEngine.merge([caption(9, "じゃあこれで決定", 434.2, 439.8)], into: halves, prompt: "")
        XCTAssertEqual(merged.map(\.japanese), ["じゃあこれで決定"])
    }

    /// A click re-hears a caption with its neighbours, and a short
    /// neighbour can come back fused into the line after it with its own
    /// words gone. The lines cover it, but say nothing of it: it stays.
    func testANeighbourWhoseWordsWereLostIsKept() {
        let captions = [
            caption(0, "そう、やっぱりそうなるよね", 162.4, 166.4), caption(1, "困るよね", 167.1, 168),
            caption(2, "今年はゆっくりすると決めたのに", 168.7, 173.3),
        ]
        let fused = [
            caption(8, "そう、やっぱりそうなるよね", 162.1, 166.4),
            caption(9, "今年はゆっくりすると決めたのに", 167.1, 173.2),
        ]
        XCTAssertEqual(
            CaptionEngine.merge(fused, into: captions, prompt: "").map(\.japanese),
            ["そう、やっぱりそうなるよね", "困るよね", "今年はゆっくりすると決めたのに"]
        )
        // Fused with its words kept, the one line stands for both.
        let whole = [
            caption(8, "そう、やっぱりそうなるよね", 162.1, 166.4),
            caption(9, "困るよね、今年はゆっくりすると決めたのに", 167.1, 173.2),
        ]
        XCTAssertEqual(
            CaptionEngine.merge(whole, into: captions, prompt: "").map(\.japanese),
            ["そう、やっぱりそうなるよね", "困るよね、今年はゆっくりすると決めたのに"]
        )
    }

    /// The neighbour before the clicked caption came back as a fragment of
    /// its tail, running a little into the clicked caption's own line. The
    /// group of them resembles the pair well enough, but the neighbour
    /// itself is covered only in part: it stays, and the fragment goes.
    func testANeighbourHeardOnlyInPartIsKept() {
        let captions = [
            caption(0, "今度は大阪に新しい店を出すことになり", 155.2, 159.6),
            caption(1, "大阪ですかすごいじゃないですか", 159.6, 162.4),
        ]
        let heard = [
            caption(8, "店を出すことになって", 158.2, 159.7),
            caption(9, "大阪ですか、すごいじゃないですか", 159.7, 162.4),
        ]
        let merged = CaptionEngine.merge(heard, into: captions, prompt: "")
        XCTAssertEqual(merged.map(\.japanese), ["今度は大阪に新しい店を出すことになり", "大阪ですか、すごいじゃないですか"])
        XCTAssertEqual(merged.map(\.id), [0, 9])
    }

    func testASentenceMissedLiveLandsWhereItWasSaid() {
        let merged = CaptionEngine.merge([caption(9, "今", 440.2, 440.8)], into: existing, prompt: "")
        XCTAssertEqual(merged.map(\.id), [0, 9, 1, 2])
    }

    /// Sentences of one utterance run into each other: the first ends where
    /// the second starts, or a little after.
    func testSentencesThatTouchKeepTheOrderTheyWereSaidIn() {
        for _ in 0..<50 {  // the grouping is a dictionary, whose order varies
            let touching = CaptionEngine.merge(
                [caption(7, "名前は山田花子です", 446.5, 449), caption(8, "どんな字を書きますか", 449, 451),
                 caption(9, "えっと", 451, 452)],
                into: existing, prompt: "")
            XCTAssertEqual(touching.map(\.id), [0, 1, 2, 7, 8, 9])
        }
        let later = CaptionEngine.merge([caption(8, "えっと", 451, 456)], into: existing, prompt: "")
        let earlier = CaptionEngine.merge([caption(7, "名前は山田花子です", 446.5, 451.8)], into: later, prompt: "")
        XCTAssertEqual(earlier.map(\.id), [0, 1, 2, 7, 8])
    }

    func testLinesWithNoMomentKeepTheirOrder() {
        let lines = (10..<16).map { Caption(id: $0, japanese: "あ", ruby: [], english: "", moment: nil) }
        for _ in 0..<50 {
            XCTAssertEqual(CaptionEngine.merge(lines, into: existing, prompt: "").map(\.id), [0, 1, 2] + Array(10..<16))
        }
    }

    func testAnotherPageAndNoMomentGoLast() {
        let elsewhere = CaptionEngine.merge([caption(9, "みなさん", 441, 442, url: "v")], into: existing, prompt: "")
        XCTAssertEqual(elsewhere.map(\.id), [0, 1, 2, 9])
        let unplaced = Caption(id: 9, japanese: "みなさん", ruby: [], english: "", moment: nil)
        XCTAssertEqual(CaptionEngine.merge([unplaced], into: existing, prompt: "").map(\.id), [0, 1, 2, 9])
    }

    func testIsCaptionedLooksAtTheStretchHeard() {
        XCTAssertTrue(CaptionEngine.isCaptioned(existing, from: VideoMoment(tabID: 1, url: "u", seconds: 441.5), spoken: 1))
        XCTAssertFalse(CaptionEngine.isCaptioned(existing, from: VideoMoment(tabID: 1, url: "u", seconds: 447), spoken: 2))
        XCTAssertFalse(CaptionEngine.isCaptioned(existing, from: VideoMoment(tabID: 2, url: "u", seconds: 441.5), spoken: 1))
    }
}

@MainActor
final class CaptionEngineListeningTests: XCTestCase {
    func testTheMacsAudioIsHeardUnlessToldOtherwise() {
        XCTAssertTrue(CaptionEngine().listensToMac)
    }

    func testTurningTheMacsAudioOffWhileIdleOnlyRemembersIt() {
        // Not captioning, there is nothing to stop: the engine starts without
        // the Mac's audio when it does start.
        let engine = CaptionEngine()
        engine.listensToMac = false
        XCTAssertFalse(engine.listensToMac)
        XCTAssertEqual(engine.status, .idle)
        XCTAssertFalse(engine.isRunning)
    }
}
