import XCTest
@testable import LiveTrans

/// Going over from one video to another under the captions: each has its
/// own run, and nothing goes on until it is asked to.
@MainActor
final class VideoSwitchTests: XCTestCase {
    private let a = ChromeScript.Tab(id: 1, title: "A", url: "https://example.com/a")
    private let b = ChromeScript.Tab(id: 2, title: "B", url: "https://example.com/b")

    private func caption(_ id: Int, tab: ChromeScript.Tab) -> Caption {
        var moment = VideoMoment(tabID: tab.id, url: tab.url, seconds: Double(id))
        moment.end = Double(id) + 1
        return Caption(id: id, japanese: "雨\(id)", ruby: [], english: "", moment: moment)
    }

    /// A running pipeline on A with captions, in Incognito.
    private func startedOnA() -> (CaptionEngine, ChromeVideo, DevPipeline) {
        let engine = CaptionEngine(), video = ChromeVideo()
        let dev = DevPipeline(engine: engine, video: video)
        dev.keeps = { false }
        dev.choose(a)
        dev.show(
            job: DevPipeline.Job(id: "ja", tabID: 1, page: a.url, step: dev.step, keeps: false), speech: [1...2]
        )
        engine.show([caption(1, tab: a), caption(2, tab: a)])
        dev.load()
        return (engine, video, dev)
    }

    func testTheFirstChoiceOnlyPinsTheTab() {
        let video = ChromeVideo()
        let dev = DevPipeline(engine: CaptionEngine(), video: video)
        dev.choose(a)
        XCTAssertEqual(video.pinned?.id, 1)
        XCTAssertEqual(dev.switches, 0)
    }

    func testEachVideoComesBackAsItWasLeftAndHeld() {
        let (engine, video, dev) = startedOnA()
        var turns: [[String]] = []
        dev.onSwitch = { turns.append([$0, $1]) }
        dev.pick("nemo", for: engine.captions[0])
        XCTAssertFalse(dev.isPaused)

        dev.choose(b)
        XCTAssertEqual(video.pinned?.id, 2)
        XCTAssertTrue(dev.isPaused, "nothing begins by itself")
        XCTAssertNil(dev.job)
        XCTAssertTrue(engine.captions.isEmpty)
        XCTAssertTrue(dev.speech.isEmpty)
        XCTAssertTrue(dev.picks.isEmpty)
        XCTAssertTrue(dev.isParked(a.url))
        XCTAssertTrue(dev.hasJobs, "the host is kept for A")

        dev.choose(a)
        XCTAssertTrue(dev.isPaused, "with captioning stopped, nothing goes on")
        XCTAssertEqual(dev.job?.id, "ja")
        XCTAssertEqual(engine.captions.map(\.id), [1, 2])
        XCTAssertEqual(dev.speech, [1...2])
        XCTAssertEqual(dev.pickedVersion(for: engine.captions[0]), "nemo")
        XCTAssertFalse(dev.isParked(a.url))
        XCTAssertEqual(turns, [[a.url, b.url], [b.url, a.url]])
    }

    func testTheSameTabChosenAgainChangesNothing() {
        let (_, _, dev) = startedOnA()
        dev.choose(a)
        XCTAssertFalse(dev.isPaused)
        XCTAssertEqual(dev.switches, 0)
    }

    /// The same page in another tab is the same run, played there.
    func testTheSamePageInAnotherTabSharesTheRun() {
        let (engine, _, dev) = startedOnA()
        dev.choose(ChromeScript.Tab(id: 7, title: "A again", url: a.url))
        XCTAssertEqual(dev.job?.id, "ja")
        XCTAssertEqual(dev.job?.tabID, 7)
        XCTAssertEqual(engine.captions.map { $0.moment?.tabID }, [7, 7])
        XCTAssertEqual(engine.captions[0].moment?.end, 2)
    }

    func testARunOfTheOtherModeDoesNotComeBack() {
        let (engine, _, dev) = startedOnA()
        dev.choose(b)
        dev.keeps = { true }
        dev.choose(a)
        XCTAssertNil(dev.job)
        XCTAssertTrue(engine.captions.isEmpty)
    }

    /// Going back and forth in Incognito leaves nothing on the Mac: no tab
    /// for the next launch, and no page, title, caption or pick in what
    /// the app keeps.
    func testSwitchingInIncognitoKeepsNothing() throws {
        let suite = "VideoSwitchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let (engine, video, dev) = startedOnA()
        video.keepsTab = { false }
        video.remember(in: defaults)
        dev.pick("nemo", for: engine.captions[0])
        dev.choose(b)
        dev.choose(a)
        dev.choose(b)
        XCTAssertNil(defaults.persistentDomain(forName: suite)?[AppSettings.lastVideoTab])
        let kept = "\(defaults.persistentDomain(forName: suite) ?? [:])"
            + "\(UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:])"
        for trace in [a.url, b.url, "雨1"] { XCTAssertFalse(kept.contains(trace), trace) }
    }

    /// Leaving Incognito lets go every run it held, on the host too.
    func testLeavingIncognitoLetsGoWhatItHeld() async throws {
        let (engine, _, dev) = startedOnA()
        JobHost.reset()
        engine.attach(JobHost.client)
        dev.start()
        dev.choose(b)
        dev.keeps = { true }
        try await wait("A stopped on the host") { JobHost.asked.contains("/prefetch/ja/stop") }
        XCTAssertTrue(dev.parked.isEmpty)
    }

    func testAProcessedVideoWaitsForLoad() {
        let (engine, _, dev) = startedOnA()
        dev.choose(ProcessedVideo(id: "p", page: "https://example.com/p"))
        XCTAssertEqual(dev.picked?.id, "p")
        XCTAssertTrue(dev.isPaused)
        XCTAssertTrue(engine.captions.isEmpty)
        // Back to the tab still pinned.
        dev.choose(a)
        XCTAssertNil(dev.picked)
        XCTAssertEqual(engine.captions.count, 2)
    }

    /// The host is told to hold the video left, a video not started waits
    /// for Start, and one started before goes on when gone back to, also
    /// when it was paused by hand.
    func testTheHostHoldsTheVideoLeftAndGoesOnWithTheOneGoneBackTo() async throws {
        let (engine, _, dev) = startedOnA()
        JobHost.reset()
        engine.attach(JobHost.client)
        dev.start()

        dev.choose(b)
        XCTAssertTrue(dev.isPaused, "B was never started")
        try await wait("A held") { JobHost.asked.contains("/prefetch/ja/pause") }
        try await wait("told so") { dev.parked[self.a.url]?.job?.paused == true }
        XCTAssertFalse(JobHost.asked.contains("/prefetch/ja/resume"))
        dev.choose(a)
        XCTAssertFalse(dev.isPaused, "A was started before")
        try await wait("A goes on") { JobHost.asked.contains("/prefetch/ja/resume") }
        try await wait("told so") { dev.job?.paused == false }

        dev.pause()
        try await wait("paused by hand") { dev.job?.paused == true }
        dev.choose(b)
        dev.choose(a)
        try await wait("A goes on again") { dev.job?.paused == false }
        XCTAssertEqual(engine.captions.count, 2)

        // Let go by the host meanwhile: its captions stay, to start again.
        JobHost.knowsJob = false
        try await wait("the job is let go") { dev.job == nil }
        XCTAssertTrue(dev.isPaused)
        XCTAssertEqual(engine.captions.count, 2)
    }

    private func wait(_ what: String, until done: () -> Bool) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(done(), what)
    }

    func testTheSidePanelHasPagesForEachVideo() {
        let book = SidePanelBook(makeAnalyzer: { SentenceAnalyzer(makeClient: { nil }) })
        let first = book.analyzer, jisho = book.jisho
        first.draft = "why は?"
        book.turn(from: "a", to: "b")
        XCTAssertFalse(book.analyzer === first)
        XCTAssertFalse(book.jisho === jisho)
        XCTAssertEqual(book.analyzer.draft, "")
        book.turn(from: "b", to: "a")
        XCTAssertTrue(book.analyzer === first)
        XCTAssertTrue(book.jisho === jisho)
        book.turn(from: "a", to: "b")
        book.keep(only: ["b"])
        book.turn(from: "b", to: "a")
        XCTAssertFalse(book.analyzer === first, "its tab was closed")
    }

    /// Both scripts are ones AppleScript can read.
    func testTheSwitchScriptCompiles() {
        for (old, new) in [(1, 2), (1, nil), (nil, 2), (2, 2)] as [(Int?, Int?)] {
            let source = ChromeScript.switchSource(from: old, to: new)
            var error: NSDictionary?
            XCTAssertEqual(NSAppleScript(source: source)?.compileAndReturnError(&error), true, "\(error ?? [:])")
            XCTAssertEqual(source.contains("set active tab index"), new != nil)
        }
        XCTAssertFalse(ChromeScript.switchSource(from: 2, to: 2).contains("\"1\""))
    }
}

/// A host with one job, "ja", that notes what it is asked.
private final class JobHost: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var paths: [String] = []
    nonisolated(unsafe) private static var known = true
    static var asked: [String] { lock.withLock { paths } }
    static var knowsJob: Bool {
        get { lock.withLock { known } }
        set { lock.withLock { known = newValue } }
    }
    static var client: ASRClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [JobHost.self]
        var client = ASRClient(baseURL: URL(string: "http://host.test/")!)
        client.session = URLSession(configuration: configuration)
        return client
    }
    static func reset() { lock.withLock { paths = []; known = true } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let path = request.url?.path ?? ""
        let known = Self.knowsJob
        Self.lock.withLock { Self.paths.append(path) }
        let body = known
            ? #"{"state": "running", "start": 0, "fetched": 10, "ready": 5, "level": 0, "count": 2, "lines": []}"#
            : #"{"error": "no such job"}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: known ? 200 : 404, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
