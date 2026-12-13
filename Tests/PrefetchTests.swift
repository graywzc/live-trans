import XCTest
@testable import LiveTrans

final class PrefetchTests: XCTestCase {
    private func caption(_ id: Int, _ from: Double, _ to: Double, tab: Int = 1, url: String = "u") -> Caption {
        var moment = VideoMoment(tabID: tab, url: url, seconds: from)
        moment.end = to
        return Caption(id: id, japanese: "\(id)", ruby: [], english: "", moment: moment)
    }

    func testTheCurrentCaptionIsTheOneBeingSpoken() {
        let captions = [caption(0, 10, 12), caption(1, 12.5, 15), caption(2, 20, 22), caption(3, 12, 14, tab: 2)]
        XCTAssertEqual(Prefetcher.current(in: captions, at: 11, tabID: 1, url: "u"), 0)
        XCTAssertEqual(Prefetcher.current(in: captions, at: 13, tabID: 1, url: "u"), 1)
        // In the gap just after a sentence it is still that sentence ...
        XCTAssertEqual(Prefetcher.current(in: captions, at: 16, tabID: 1, url: "u"), 1)
        // ... but not once the pause has gone on.
        XCTAssertNil(Prefetcher.current(in: captions, at: 18, tabID: 1, url: "u"))
        XCTAssertNil(Prefetcher.current(in: captions, at: 5, tabID: 1, url: "u"))
        XCTAssertEqual(Prefetcher.current(in: captions, at: 13, tabID: 2, url: "u"), 3)
        XCTAssertNil(Prefetcher.current(in: captions, at: 13, tabID: 1, url: "v"))
    }

    func testBetweenSentencesTheVideoIsAfterTheLastOne() {
        let captions = [caption(0, 10, 12), caption(1, 12.5, 15), caption(2, 60, 62), caption(3, 30, 32, tab: 2)]
        // A long pause in the talk leaves it after the sentence before ...
        XCTAssertEqual(
            Prefetcher.lull(in: captions, at: 40.7, tabID: 1, url: "u"), Lull(captionID: 1, isAfter: true, seconds: 40)
        )
        XCTAssertEqual(
            Prefetcher.lull(in: captions, at: 300, tabID: 1, url: "u"), Lull(captionID: 2, isAfter: true, seconds: 300)
        )
        // ... and before anything is said, before the first one to come.
        XCTAssertEqual(
            Prefetcher.lull(in: captions, at: 5, tabID: 1, url: "u"), Lull(captionID: 0, isAfter: false, seconds: 5)
        )
        XCTAssertEqual(
            Prefetcher.lull(in: captions, at: 40, tabID: 2, url: "u"), Lull(captionID: 3, isAfter: true, seconds: 40)
        )
        XCTAssertNil(Prefetcher.lull(in: captions, at: 40, tabID: 1, url: "v"))
    }

    @MainActor
    func testSpaceStopsAndStartsTheVideoWhereItIsAtOnce() {
        let prefetcher = Prefetcher(engine: CaptionEngine(), video: ChromeVideo())
        // Playing from 10 s, two seconds ago.
        prefetcher.show(
            playhead: VideoMoment(tabID: 1, url: "u", seconds: 10, rate: 1, playing: true), at: Date().addingTimeInterval(-2)
        )
        prefetcher.toggledByKey()
        let stopped = prefetcher.position ?? 0
        XCTAssertEqual(stopped, 12, accuracy: 0.1, "stopped where it had got to, not where it was last read")
        XCTAssertEqual(prefetcher.playhead?.playing, false)
        XCTAssertEqual(prefetcher.position ?? 0, stopped, accuracy: 1e-9, "and held there")
        prefetcher.toggledByKey()
        XCTAssertEqual(prefetcher.playhead?.playing, true)
        XCTAssertEqual(prefetcher.position ?? 0, stopped, accuracy: 0.05, "going on from there")
    }

    func testTheBarScalesToTheLongestOfWhatItKnows() {
        XCTAssertEqual(VideoBar.fraction(30, of: 120), 0.25)
        XCTAssertEqual(VideoBar.fraction(150, of: 120), 1)
        XCTAssertEqual(VideoBar.fraction(-1, of: 120), 0)
        XCTAssertEqual(VideoBar.fraction(1, of: 0), 0)
    }

    func testAPlaceOnTheBarIsAPlaceInTheVideo() {
        XCTAssertEqual(VideoBar.seconds(at: 100, in: 400, of: 1200), 300)
        XCTAssertEqual(VideoBar.seconds(at: -20, in: 400, of: 1200), 0)
        XCTAssertEqual(VideoBar.seconds(at: 900, in: 400, of: 1200), 1200)
        XCTAssertEqual(VideoBar.seconds(at: 10, in: 0, of: 1200), 0)
    }

    /// The caption being played is followed in either mode, over the
    /// captions DevPipeline makes.
    @MainActor
    func testThePlayingCaptionIsFollowed() {
        let engine = CaptionEngine()
        let prefetch = Prefetcher(engine: engine, video: ChromeVideo())
        engine.add([
            CaptionPair(ja: "あ", en: "a", start: 4, end: 6),
            CaptionPair(ja: "い", en: "i", start: 7, end: 9),
        ], tabID: 1, url: "https://example.com/v")
        prefetch.followPlayhead()
        XCTAssertNil(prefetch.currentCaptionID, "no video, nothing followed")
        prefetch.show(playhead: VideoMoment(tabID: 1, url: "https://example.com/v", seconds: 7.5))
        prefetch.followPlayhead()
        XCTAssertEqual(prefetch.currentCaptionID, engine.captions.last?.id)
        XCTAssertEqual(prefetch.playingCaptionID, engine.captions.last?.id)
    }

    /// The other recognizers' texts go under the caption with the same
    /// times, in the order shown, those not yet in left out.
    func testOtherRecognizersTextsGoToTheCaptionWithTheirTimes() throws {
        var moment = VideoMoment(tabID: 1, url: "p", seconds: 4.2)
        moment.end = 8
        let caption = Caption(id: 1, japanese: "あ", ruby: [], english: "a", moment: moment)
        let data = Data(#"{"analysed": 3, "speech": [], "others": [{"start": 0, "end": 4, "nemo": "甲"}, {"start": 4.2, "end": 8, "qwen": "乙", "nemo": "丙", "nemo_en": "丁"}]}"#.utf8)
        let others = try XCTUnwrap(JSONDecoder().decode(StepFindings.self, from: data).others)
        let heard = DevPipeline.heard(others, over: caption)
        XCTAssertEqual(heard.map(\.label), ["nemo", "qwen"])
        XCTAssertEqual(heard.map(\.text), ["丙", "乙"])
        XCTAssertEqual(heard.map(\.english), ["丁", ""], "each with its own translation, once in")
        XCTAssertTrue(DevPipeline.heard(Array(others.prefix(1)), over: caption).isEmpty)
        // A caption nemo's text was chosen for has k2's under it, and not nemo's again.
        var nemos = caption
        nemos.heardBy = "nemo"
        let k2 = try XCTUnwrap(JSONDecoder().decode(StepFindings.self, from: Data(
            #"{"analysed": 3, "speech": [], "others": [{"start": 4.2, "end": 8, "k2": "戊", "k2_en": "己", "qwen": "乙", "nemo": "丙"}]}"#.utf8
        )).others)
        let underNemo = DevPipeline.heard(k2, over: nemos)
        XCTAssertEqual(underNemo.map(\.label), ["k2", "qwen"])
        XCTAssertEqual(underNemo.map(\.english), ["己", ""])
        XCTAssertEqual(nemos.ownRecognizer, "nemo")
        XCTAssertEqual(caption.ownRecognizer, "k2", "a host that names none: k2's")
        // Analysed as captions of their own: ids no caption has, and none shared.
        // The last, past the others', is the typed text's.
        let ids = (1...50).flatMap { id in (0...OtherHearing.versions.count).map { DevPipeline.otherID(of: id, $0) } }
        XCTAssertTrue(ids.allSatisfy { $0 < 0 })
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    /// The host's choice among the recognizers is a pick made for the person:
    /// shown alone until they pick another; picking the host's choice again
    /// keeps nothing.
    func testTheHostsChoiceIsAPickMadeForThePerson() {
        var caption = Caption(id: 1, japanese: "あ", ruby: [], english: "a")
        caption.heardBy = "nemo"
        XCTAssertEqual(caption.shownPick(nil, hasOthers: true), "nemo", "chosen for them")
        XCTAssertNil(caption.shownPick(nil, hasOthers: false), "nothing to choose from")
        XCTAssertNil(caption.pickToKeep(nil), "typed text taken back: the host's choice")
        XCTAssertEqual(caption.pickToKeep("qwen"), .recognizer("qwen"))
        XCTAssertEqual(caption.shownPick("qwen", hasOthers: true), "qwen")
        XCTAssertNil(caption.pickToKeep("nemo"), "the host's choice again keeps nothing")
        XCTAssertEqual(caption.pickToKeep(.typed("い")), .typed("い"))
        // From a host that chooses nothing, picks are as they were.
        let plain = Caption(id: 2, japanese: "あ", ruby: [], english: "a")
        XCTAssertNil(plain.shownPick(nil, hasOthers: true))
        XCTAssertNil(plain.pickToKeep(nil))
        XCTAssertEqual(plain.pickToKeep("k2"), .recognizer("k2"))
    }

    /// A click on the name shown alone shows every version in that row and
    /// sends nothing; only picking another from among them is a pick.
    func testShowingEveryVersionIsTheRowsOwnAndPicksNothing() {
        var shown = VersionsShown()
        var sent: [String?] = []
        XCTAssertEqual(shown.shown("nemo"), "nemo")
        shown.click(nil, picked: "nemo") { sent.append($0) }
        XCTAssertNil(shown.shown("nemo"), "all of them")
        XCTAssertEqual(sent, [], "nothing kept or sent")
        shown.click("nemo", picked: "nemo") { sent.append($0) }
        XCTAssertEqual(shown.shown("nemo"), "nemo", "the same one again: shown alone")
        XCTAssertEqual(sent, [])
        shown.click(nil, picked: "nemo") { sent.append($0) }
        shown.click("qwen", picked: "nemo") { sent.append($0) }
        XCTAssertEqual(sent, ["qwen"], "another: a pick")
        XCTAssertEqual(shown.shown("qwen"), "qwen")

        // Typed text taken back is dropped, and what was heard shows.
        shown.click(nil, picked: Pick.typedName) { sent.append($0) }
        XCTAssertEqual(sent, ["qwen", nil])
        XCTAssertNil(shown.shown("nemo"))
        shown.typed()
        XCTAssertEqual(shown.shown(Pick.typedName), Pick.typedName, "typed: it shows alone")
    }

    /// Incognito's picks are the captions' own, in memory, and go with them.
    @MainActor
    func testAPickInIncognitoLastsUntilTheCaptionsAreCleared() {
        let dev = DevPipeline(engine: CaptionEngine(), video: ChromeVideo())
        dev.keeps = { false }
        let first = caption(1, 1, 2), second = caption(2, 3, 4)
        dev.pick("nemo", for: first)
        XCTAssertEqual(dev.pickedVersion(for: first), "nemo")
        XCTAssertNil(dev.pickedVersion(for: second))
        dev.pick(nil, for: first)
        XCTAssertNil(dev.pickedVersion(for: first), "taken back")
        dev.pick("qwen", for: second)
        dev.captionsCleared()
        XCTAssertNil(dev.pickedVersion(for: second), "cleared with the captions")
    }

    /// Incognito keeps nothing, so there is no typing there: text typed
    /// anyway leaves the caption as it was heard.
    @MainActor
    func testTypingInIncognitoChangesNothing() {
        let dev = DevPipeline(engine: CaptionEngine(), video: ChromeVideo())
        dev.keeps = { false }
        let first = caption(1, 1, 2)
        dev.type("雨が降ってきた", for: first)
        XCTAssertNil(dev.typed(for: first))
        XCTAssertNil(dev.pickedVersion(for: first))
        dev.pick("nemo", for: first)
        dev.type("晴れた", for: first)
        XCTAssertEqual(dev.pickedVersion(for: first), "nemo", "the pick stays")
    }

    /// Another tab, or another page in the job's tab, is another video,
    /// which Default goes over to; the same page again is not.
    func testAnotherTabOrPageIsAnotherVideo() {
        let job = DevPipeline.Job(id: "j", tabID: 1, page: "https://example.tv/watch?v=1", step: .speechMean)
        func probe(tab: Int, page: String) -> MediaProbe {
            MediaProbe(tabID: tab, page: page, duration: 600, source: nil, manifest: nil, encrypted: false, userAgent: "ua")
        }
        XCTAssertFalse(DevPipeline.isAnotherVideo(probe(tab: 1, page: "https://example.tv/watch?v=1"), than: job))
        XCTAssertTrue(DevPipeline.isAnotherVideo(probe(tab: 1, page: "https://example.tv/watch?v=2"), than: job))
        XCTAssertTrue(DevPipeline.isAnotherVideo(probe(tab: 2, page: "https://example.tv/watch?v=1"), than: job))
    }

    /// A page may play a clip before its video in the same player, and
    /// nothing in it says so: the job begun over the clip is left when the
    /// page goes on to another media of another length.
    func testThePageGoingOnToAnotherMediaOfAnotherLengthIsAnotherVideo() {
        let page = "https://example.tv/watch?v=1"
        func probe(_ source: String?, _ duration: Double?) -> MediaProbe {
            MediaProbe(
                tabID: 1, page: page, duration: duration, source: source, manifest: nil, encrypted: false, userAgent: "ua"
            )
        }
        let clip = "https://example.tv/clip.mp4", video = "https://example.tv/video.mp4"
        var job = DevPipeline.Job(
            id: "j", tabID: 1, page: page, step: .speechMean, duration: 20, media: clip, length: 20
        )
        XCTAssertFalse(DevPipeline.isAnotherVideo(probe(clip, 20), than: job), "the clip still playing")
        XCTAssertTrue(DevPipeline.isAnotherVideo(probe(video, 1440), than: job), "the video after it")
        XCTAssertFalse(DevPipeline.isAnotherVideo(probe(video, nil), than: job), "its length not known yet")
        XCTAssertFalse(DevPipeline.isAnotherVideo(probe(clip, 1440), than: job), "the same media, grown")
        XCTAssertFalse(DevPipeline.isAnotherVideo(probe(video, 20.5), than: job), "another link to the same length")
        // The host had the page's video kept and gave the job its length:
        // the job is that video's, with the clip playing and after it.
        job.duration = 1440
        XCTAssertFalse(DevPipeline.isAnotherVideo(probe(clip, 20), than: job))
        XCTAssertFalse(DevPipeline.isAnotherVideo(probe(video, 1440), than: job))
        // A job that began with no probe (a processed video opened from
        // the list) stays through whatever its page plays first.
        let opened = DevPipeline.Job(id: "k", tabID: 1, page: page, step: .speechMean, duration: 1440)
        XCTAssertFalse(DevPipeline.isAnotherVideo(probe(clip, 20), than: opened))
    }

    /// k2 reaches where its captions are made, the others the furthest
    /// caption each heard; once k2 is done, it and each other one that heard
    /// every caption reach the end.
    func testEachRecognizerReachesAsFarAsItHasCaptioned() {
        let own = [10.0...14, 20...25, 40...44].map { DevPipeline.OwnCaption(range: $0) }
        let others = [
            OtherHearing(start: 10, end: 14, nemo: "甲", qwen: "甲"),
            OtherHearing(start: 20, end: 25, nemo: "乙"),
        ]
        func reach(_ captions: String, ready: Double, _ others: [OtherHearing]) -> [String] {
            DevPipeline.reached(captions: captions, ready: ready, total: 600, own: own, others: others)
                .map { "\($0.label) \(Int($0.seconds))" }
        }
        XCTAssertEqual(reach("running", ready: 30, others), ["k2 44", "nemo 25", "qwen 14"], "k2 at least to its last caption")
        XCTAssertEqual(reach("running", ready: 50, []), ["k2 50", "nemo 0", "qwen 0"])
        XCTAssertEqual(reach("done", ready: 50, others), ["k2 600", "nemo 25", "qwen 14"])
        let heardAll = others + [OtherHearing(start: 40, end: 44, nemo: "丙")]
        XCTAssertEqual(reach("done", ready: 0, heardAll), ["k2 600", "nemo 600", "qwen 14"], "from the cache: done at once")
    }

    /// Heard as equals, each caption is the chosen recognizer's text, the
    /// others' beside it: the chosen one heard it too, and one that heard
    /// nothing there has nothing to come. Only where the host says one
    /// failed (its worker died on the batch) is there a gap on its bars,
    /// which then reach the end rather than never being done.
    func testOnlyWhereTheHostSaysARecognizerFailedIsThereAGap() {
        typealias Own = DevPipeline.OwnCaption
        let own = [
            Own(range: 2...6, heardBy: "qwen"),
            Own(range: 10...14, heardBy: "nemo"),
            Own(range: 20...25, heardBy: "nemo"),
            Own(range: 30...33, heardBy: "k2"),
        ]
        var others = [
            OtherHearing(start: 2, end: 6, k2: "甲", k2English: "a", missed: ["nemo"]),
            OtherHearing(start: 10, end: 14, k2: "乙", qwen: "乙", k2English: "b", qwenEnglish: "b"),
            OtherHearing(start: 20, end: 25, k2: "丙", qwen: "丙", k2English: "c"),
            // Over music only k2 heard words.
            OtherHearing(start: 30, end: 33),
        ]
        func line(_ result: [(label: String, seconds: Double)]) -> [String] { result.map { "\($0.label) \(Int($0.seconds))" } }
        XCTAssertEqual(line(DevPipeline.reached(captions: "done", ready: 0, total: 600, own: own, others: others)),
                       ["k2 600", "nemo 600", "qwen 600"])
        XCTAssertEqual(line(DevPipeline.translated(captions: "done", total: 600, own: own, others: others)),
                       ["k2 600", "nemo 600", "qwen 33"], "qwen's text over 20–25 is still to be translated")
        others[2].qwenEnglish = "c"
        XCTAssertEqual(line(DevPipeline.translated(captions: "done", total: 600, own: own, others: others)),
                       ["k2 600", "nemo 600", "qwen 600"])
        XCTAssertEqual(DevPipeline.holes(own: own, others: others), ["nemo captioning": [2...6], "Translating nemo captions": [2...6]])
        // k2's early lines are still being heard by the others; left over
        // once the captions are done, they count for nothing.
        let early = own + [Own(range: 40...44, draft: true)]
        XCTAssertEqual(line(DevPipeline.reached(captions: "running", ready: 50, total: 600, own: early, others: others)),
                       ["k2 50", "nemo 33", "qwen 33"])
        XCTAssertEqual(line(DevPipeline.reached(captions: "done", ready: 50, total: 600, own: early, others: others)),
                       ["k2 600", "nemo 600", "qwen 600"])
    }

    /// Each reaches the furthest caption with its translation; once k2 is
    /// done, the whole video for each with every caption translated.
    func testEachRecognizerIsTranslatedAsFarAsItsTranslationsGo() {
        let own = [(10.0...14, true), (20...25, true), (40...44, false)].map { DevPipeline.OwnCaption(range: $0, english: $1) }
        var others = [
            OtherHearing(start: 10, end: 14, nemo: "甲", qwen: "甲", nemoEnglish: "a", qwenEnglish: "a"),
            OtherHearing(start: 20, end: 25, nemo: "乙", qwen: "乙", nemoEnglish: ""),
            OtherHearing(start: 40, end: 44, nemo: "丙"),
        ]
        func reach(_ captions: String, _ own: [DevPipeline.OwnCaption]) -> [String] {
            DevPipeline.translated(captions: captions, total: 600, own: own, others: others)
                .map { "\($0.label) \(Int($0.seconds))" }
        }
        // One the translator left in Japanese ("") counts as done with.
        XCTAssertEqual(reach("running", own), ["k2 25", "nemo 25", "qwen 14"])
        XCTAssertEqual(reach("done", own), ["k2 25", "nemo 25", "qwen 14"], "k2's last line has no translation")
        others[2].nemoEnglish = "c"
        let allEnglish = own.map { DevPipeline.OwnCaption(range: $0.range) }
        XCTAssertEqual(reach("done", allEnglish), ["k2 600", "nemo 600", "qwen 14"])
        XCTAssertEqual(reach("running", allEnglish), ["k2 44", "nemo 44", "qwen 14"], "not the whole video until k2 is done")
    }

    /// Each official line goes to the caption it overlaps most; one too
    /// slight an overlap, or none, is left out; a caption may take several.
    func testOfficialSubtitlesAreMatchedToTheCaptionTheyOverlapMost() {
        func caption(_ id: Int, _ start: Double, _ end: Double) -> Caption {
            var moment = VideoMoment(tabID: 1, url: "p", seconds: start)
            moment.end = end
            return Caption(id: id, japanese: "あ", ruby: [], english: "a", moment: moment)
        }
        let captions = [caption(1, 0, 4), caption(2, 4.2, 8)]
        let lines = [
            ReferenceLine(start: 0.5, end: 2, text: "甲"),
            ReferenceLine(start: 2.2, end: 5, text: "乙"),  // 1.8 s with the first, 0.8 s with the second
            ReferenceLine(start: 5.5, end: 7, text: "丙"),
            ReferenceLine(start: 7.95, end: 9, text: "丁"),  // 0.05 s: too slight
            ReferenceLine(start: 20, end: 21, text: "戊"),
        ]
        XCTAssertEqual(DevPipeline.match(lines, to: captions), [1: ["甲", "乙"], 2: ["丙"]])
        let decoded = try? JSONDecoder().decode(ReferenceLine.self, from: Data(#"{"start":1.5,"end":3,"text":"今天"}"#.utf8))
        XCTAssertEqual(decoded, ReferenceLine(start: 1.5, end: 3, text: "今天"))
    }

    func testStatusDecodes() throws {
        let json = #"{"state":"running","error":null,"duration":90.5,"fetched":60,"ready":35.8,"level":1200.5,"count":12,"lines":[{"ja":"あ","en":"a","start":35,"end":36}]}"#
        let status = try JSONDecoder().decode(PrefetchStatus.self, from: Data(json.utf8))
        // A server from before jobs could begin anywhere doesn't say where.
        XCTAssertNil(status.start)
        let later = #"{"state":"running","start":597,"fetched":700,"ready":660.2,"count":0,"lines":[]}"#
        XCTAssertEqual(try JSONDecoder().decode(PrefetchStatus.self, from: Data(later.utf8)).start, 597)
        // A dev job tells how its captions go; a server from before does not.
        XCTAssertNil(status.captions)
        let dev = #"{"state":"done","fetched":90,"ready":90,"count":3,"lines":[],"step":"speech","captions":"failed: timeout"}"#
        XCTAssertEqual(try JSONDecoder().decode(PrefetchStatus.self, from: Data(dev.utf8)).captions, "failed: timeout")
        XCTAssertEqual(status.state, "running")
        XCTAssertEqual(status.ready, 35.8)
        XCTAssertEqual(status.count, 12)
        XCTAssertEqual(status.lines, [CaptionPair(ja: "あ", en: "a", start: 35, end: 36)])
    }

    func testTheVideoMovedIsToldFromOneThatPlayedOnOrStalled() {
        let at = Date()
        let playing = VideoMoment(tabID: 1, url: "u", seconds: 100, rate: 1, playing: true)
        let moment = { (seconds: Double) in VideoMoment(tabID: 1, url: "u", seconds: seconds, rate: 1, playing: true) }
        // Played on a second, or held up a moment by Chrome: not moved.
        XCTAssertFalse(Prefetcher.wasMoved(from: playing, at: at, to: moment(101), at: at + 1))
        XCTAssertFalse(Prefetcher.wasMoved(from: playing, at: at, to: moment(99.5), at: at + 1))
        // Clicked far on, or back.
        XCTAssertTrue(Prefetcher.wasMoved(from: playing, at: at, to: moment(700), at: at + 1))
        XCTAssertTrue(Prefetcher.wasMoved(from: playing, at: at, to: moment(40), at: at + 1))
        // Paused, it stays where it was.
        let paused = VideoMoment(tabID: 1, url: "u", seconds: 100, rate: 1, playing: false)
        XCTAssertFalse(Prefetcher.wasMoved(from: paused, at: at, to: moment(100), at: at + 10))
        XCTAssertTrue(Prefetcher.wasMoved(from: paused, at: at, to: moment(110), at: at + 10))
    }

    func testAPlacePastTheCaptionsIsAheadFetchedYetOrNot() {
        var job = DevPipeline.Job(id: "j", tabID: 1, page: "u", step: .speechMean)
        job.fetched = 1800
        job.ready = 300
        XCTAssertFalse(DevPipeline.isAhead(of: job, at: 200), "captioned already")
        XCTAssertTrue(DevPipeline.isAhead(of: job, at: 900))
        // Not fetched yet: the host goes on from there once it is.
        XCTAssertTrue(DevPipeline.isAhead(of: job, at: 1900))
        job.duration = 1850
        XCTAssertFalse(DevPipeline.isAhead(of: job, at: 1900), "past the end")
        job.duration = nil
        job.state = "done"
        XCTAssertFalse(DevPipeline.isAhead(of: job, at: 1900), "no more audio to come")
        job.state = "running"
        // Once played ahead into, each stretch by its own captions.
        job.stretches = [
            CaptionStretch(start: 0, end: 900, ready: 300, spoken: 0, cut: 0),
            CaptionStretch(start: 900, end: nil, ready: 1000, spoken: 900, cut: 900),
        ]
        XCTAssertTrue(DevPipeline.isAhead(of: job, at: 600), "passed over")
        XCTAssertFalse(DevPipeline.isAhead(of: job, at: 950))
        XCTAssertTrue(DevPipeline.isAhead(of: job, at: 1500))
    }

    func testStatusTellsTheStretchesTheCaptionsAreMadeOver() throws {
        let json = #"{"state":"running","fetched":1800,"ready":300,"count":0,"lines":[],"stretches":[{"start":0,"end":900,"ready":300,"spoken":0,"cut":0},{"start":900,"end":null,"ready":1000,"spoken":900,"cut":900}]}"#
        let status = try JSONDecoder().decode(PrefetchStatus.self, from: Data(json.utf8))
        XCTAssertEqual(status.stretches, [
            CaptionStretch(start: 0, end: 900, ready: 300, spoken: 0, cut: 0),
            CaptionStretch(start: 900, end: nil, ready: 1000, spoken: 900, cut: 900),
        ])
    }

    @MainActor
    func testFetchedLinesLandByVideoTimeAndReplaceWhatWasHeardLive() {
        let engine = CaptionEngine()
        // A line captioned live, roughly placed; the fetched ones cover it
        // and add the rest, and one without a place is left out.
        engine.add([CaptionPair(ja: "昨日は友達と", en: "", start: 10, end: 12)], tabID: 1, url: "u")
        engine.add([
            CaptionPair(ja: "昨日は友達と行きました", en: "Yesterday", start: 10, end: 12.5),
            CaptionPair(ja: "とても美味しかった", en: "Tasty", start: 13, end: 15),
            CaptionPair(ja: "置き場所なし", en: ""),
        ], tabID: 1, url: "u")
        XCTAssertEqual(engine.captions.map(\.japanese), ["昨日は友達と行きました", "とても美味しかった"])
        XCTAssertEqual(engine.captions.map(\.english), ["Yesterday", "Tasty"])
        XCTAssertEqual(engine.captions[1].moment?.end, 15)
    }

    /// k2's early lines show dimmed, and give way to the batch's own at
    /// its settling line, whatever they say; a line no two agreed on
    /// stays dimmed.
    @MainActor
    func testEarlyLinesShowDimmedAndGiveWayWhenTheirBatchSettles() {
        let engine = CaptionEngine()
        engine.add([CaptionPair(ja: "前の文", en: "before", start: 2, end: 4)], tabID: 1, url: "u")
        engine.add([
            CaptionPair(ja: "雨だね", en: "rain", start: 10, end: 11.5, heardBy: "k2", draft: true),
            CaptionPair(ja: "行こうか", en: "go", start: 12, end: 13, heardBy: "k2", draft: true),
        ], tabID: 1, url: "u")
        XCTAssertEqual(engine.captions.map(\.japanese), ["前の文", "雨だね", "行こうか"])
        XCTAssertEqual(engine.captions.map(\.isTentative), [false, true, true])
        // Settled in the same poll as more early lines of the next batch.
        engine.add([
            CaptionPair(ja: "次の", en: "next", start: 20, end: 21, heardBy: "k2", draft: true),
            CaptionPair(ja: "", en: "", settles: [9, 14]),
            CaptionPair(ja: "雨が降るね、行こう", en: "rain, go", start: 10, end: 13, heardBy: "nemo"),
            CaptionPair(ja: "ららら", en: "la", start: 15, end: 16, heardBy: "k2", agreed: false),
        ], tabID: 1, url: "u")
        XCTAssertEqual(engine.captions.map(\.japanese), ["前の文", "雨が降るね、行こう", "ららら", "次の"])
        XCTAssertEqual(engine.captions.map(\.isTentative), [false, false, true, true])
        XCTAssertEqual(engine.captions[1].heardBy, "nemo")
    }

    /// The sentence being played is an early line, replaced as its batch
    /// settles: the one in its place is the one being played at once, not
    /// at the next look a quarter of a second on.
    @MainActor
    func testTheCaptionBeingPlayedIsFoundAgainAsSoonAsItIsReplaced() {
        let engine = CaptionEngine()
        let prefetch = Prefetcher(engine: engine, video: ChromeVideo())
        engine.add([
            CaptionPair(ja: "雨だね", en: "rain", start: 10, end: 12, heardBy: "k2", draft: true),
        ], tabID: 1, url: "u")
        prefetch.show(playhead: VideoMoment(tabID: 1, url: "u", seconds: 11, playing: false))
        prefetch.followPlayhead()
        let early = engine.captions[0].id
        XCTAssertEqual(prefetch.playingCaptionID, early)

        engine.add([
            CaptionPair(ja: "", en: "", settles: [9, 13]),
            CaptionPair(ja: "雨が降るね", en: "it rains", start: 10, end: 12, heardBy: "nemo"),
        ], tabID: 1, url: "u")
        XCTAssertNotEqual(engine.captions[0].id, early)
        XCTAssertEqual(prefetch.playingCaptionID, engine.captions[0].id)
    }

    /// The host's lines decode with what marks an early one.
    func testAnEarlyLineAndASettlingLineDecode() throws {
        let data = Data(#"[{"ja": "雨", "en": "rain", "start": 1, "end": 2, "heard_by": "k2", "draft": true}, {"ja": "", "en": "", "settles": [0, 3]}, {"ja": "雨", "en": "rain", "start": 1, "end": 2, "agreed": false}]"#.utf8)
        let lines = try JSONDecoder().decode([CaptionPair].self, from: data)
        XCTAssertEqual(lines.map(\.draft), [true, nil, nil])
        XCTAssertEqual(lines[1].settles, [0, 3])
        XCTAssertEqual(lines[2].agreed, false)
    }
}
