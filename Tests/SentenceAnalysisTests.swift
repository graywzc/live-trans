import SwiftUI
import XCTest
@testable import LiveTrans

final class SentenceAnalysisTests: XCTestCase {
    private let sentence = "昨日は食べられなかった。"
    private let answer = """
        {"zh": "昨天没能吃。"}
        {"w": "昨日", "r": "きのう", "base": "昨日", "pos": "名词", "change": "", "meaning": "昨天"}
        {"w": "は", "r": "は", "base": "は", "pos": "助词", "change": "", "meaning": "提示主题"}
        {"w": "食べられなかった", "r": "たべられなかった", "base": "食べる", "pos": "动词", "change": "食べる → 可能形 → 否定 → 过去", "meaning": "没能吃"}
        {"w": "。", "r": "", "base": "", "pos": "", "change": "", "meaning": ""}
        """

    private func events(from content: String, pieceLength: Int) -> [AnalysisEvent] {
        var parser = AnalysisStreamParser()
        var events: [AnalysisEvent] = []
        var rest = Substring(content)
        while !rest.isEmpty {
            events += parser.consume(content: String(rest.prefix(pieceLength)))
            rest = rest.dropFirst(pieceLength)
        }
        return events + parser.finish()
    }

    private func words(_ events: [AnalysisEvent]) -> [AnalyzedWord] {
        events.compactMap { if case .word(let word) = $0 { word } else { nil } }
    }

    func testLinesAreParsedHoweverTheStreamIsCut() {
        let whole = events(from: answer, pieceLength: answer.count)
        XCTAssertEqual(whole.first, .translation("昨天没能吃。"))
        XCTAssertEqual(words(whole).map(\.surface), ["昨日", "は", "食べられなかった", "。"])
        XCTAssertEqual(words(whole)[2].base, "食べる")
        XCTAssertEqual(words(whole)[2].change, "食べる → 可能形 → 否定 → 过去")
        XCTAssertEqual(words(whole).map(\.id), [0, 1, 2, 3])
        XCTAssertEqual(words(whole).map(\.isPunctuation), [false, false, false, true])

        XCTAssertEqual(events(from: answer, pieceLength: 1), whole)
        XCTAssertEqual(events(from: answer, pieceLength: 7), whole)
    }

    func testAnythingElseInTheAnswerIsDropped() {
        let noisy = "```json\n<think>hmm</think>\n" + answer + "\n```\n以上です。"
        XCTAssertEqual(events(from: noisy, pieceLength: 5), events(from: answer, pieceLength: 5))
    }

    func testServerSentEventsCarryTheContent() {
        var parser = AnalysisStreamParser()
        XCTAssertEqual(parser.consume(sseLine: #"data: {"choices":[{"delta":{"role":"assistant"}}]}"#), [])
        XCTAssertEqual(parser.consume(sseLine: #"data: {"choices":[{"delta":{"content":"{\"zh\": \"你"}}]}"#), [])
        XCTAssertEqual(
            parser.consume(sseLine: #"data: {"choices":[{"delta":{"content":"好\"}\n"}}]}"#),
            [.translation("你好")]
        )
        // Reasoning is not content, whatever the server does with the request
        // not to think.
        XCTAssertEqual(parser.consume(sseLine: #"data: {"choices":[{"delta":{"reasoning_content":"{\"zh\": \"x\"}\n"}}]}"#), [])
        XCTAssertEqual(parser.consume(sseLine: "data: [DONE]"), [])
        XCTAssertEqual(parser.consume(sseLine: ": keep-alive"), [])
    }

    /// Stateless: the request is the instructions and the one sentence.
    func testRequestCarriesOnlyTheSentence() throws {
        let client = AnalysisClient(baseURL: URL(string: "http://gpu:8020/v1")!, model: "qwen")
        for sentence in ["最初の文。", "次の文。"] {
            let request = client.request(for: sentence)
            XCTAssertEqual(request.url?.absoluteString, "http://gpu:8020/v1/chat/completions")
            let body = try XCTUnwrap(
                JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            )
            XCTAssertEqual(body["model"] as? String, "qwen")
            XCTAssertEqual(body["stream"] as? Bool, true)
            let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
            XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
            XCTAssertEqual(messages[0]["content"], AnalysisFormat.instructions)
            XCTAssertEqual(messages[1]["content"], sentence)
        }
        // Nor does the answer land in a cache on disk.
        XCTAssertEqual(client.session.configuration.urlCache?.diskCapacity ?? 0, 0)
    }

    /// A follow-up carries what the panel shows: each sentence analyzed,
    /// with the questions asked after it, since the server has kept none of it.
    func testFollowUpCarriesTheAnalysesAndTheEarlierQuestions() throws {
        let all = events(from: answer, pieceLength: 50)
        var first = Analysis(id: 0, captionID: 3, sentence: sentence, tokenizerRuby: [])
        first.chinese = "昨天没能吃。"
        first.words = words(all)
        first.phase = .done
        var second = Analysis(id: 3, captionID: 4, sentence: "次", tokenizerRuby: [])
        second.chinese = "下一个"
        second.phase = .done
        let thread: [SentenceAnalyzer.ThreadItem] = [
            .analysis(first),
            .followUp(FollowUp(id: 1, question: "为什么用は？", raw: "<think>は…</think>\n表示**对比**。")),
            .lookup(Lookup(id: 2, text: "昨日", sentence: sentence)),
            .analysis(second),
            .followUp(FollowUp(id: 4, question: "没有回答的问题", error: "timed out")),
            .analysis(Analysis(id: 5, captionID: 5, sentence: "失敗", tokenizerRuby: [], phase: .failed("timed out"))),
        ]
        let messages = FollowUpFormat.messages(asking: "那が呢？", after: thread)
        XCTAssertEqual(
            messages.map { $0.role }, ["system", "user", "assistant", "user", "assistant", "user", "assistant", "user"]
        )
        XCTAssertEqual(messages[0].content, FollowUpFormat.instructions)
        XCTAssertEqual(messages[1].content, "句子：\(sentence)")
        let breakdown = messages[2].content
        XCTAssertTrue(breakdown.hasPrefix("翻译：昨天没能吃。"))
        XCTAssertTrue(breakdown.contains("食べられなかった｜たべられなかった｜食べる｜动词｜食べる → 可能形 → 否定 → 过去｜没能吃"))
        XCTAssertTrue(breakdown.contains("昨日｜きのう｜昨日｜名词｜—｜昨天"))
        XCTAssertFalse(breakdown.contains("。｜"))
        XCTAssertEqual(messages[3].content, "为什么用は？")
        XCTAssertEqual(messages[4].content, "表示**对比**。")
        XCTAssertEqual(messages[5].content, "句子：次")
        XCTAssertEqual(messages[6].content, "翻译：下一个")
        XCTAssertEqual(messages[7].content, "那が呢？")

        let client = AnalysisClient(baseURL: URL(string: "http://gpu:8020/v1")!, model: "qwen")
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(client.request(messages: messages).httpBody)) as? [String: Any]
        )
        XCTAssertEqual(body["messages"] as? [[String: String]], messages.map { ["role": $0.role, "content": $0.content] })
    }

    func testPicturesGoAsContentPartsWithTheirQuestion() throws {
        let picture = PastedImage(jpeg: Data([0xFF, 0xD8, 0xFF]), width: 1, height: 1)
        let thread: [SentenceAnalyzer.ThreadItem] = [
            .followUp(FollowUp(id: 0, question: "", images: [picture], raw: "写着「禁止」。")),
        ]
        let messages = FollowUpFormat.messages(asking: "读音呢？", images: [picture, picture], after: thread)
        XCTAssertEqual(messages.map(\.role), ["system", "user", "assistant", "user"])
        XCTAssertEqual(messages[1].content, FollowUpFormat.pictureQuestion)
        XCTAssertEqual(messages[1].images, [picture])
        XCTAssertEqual(messages[3].content, "读音呢？")

        let client = AnalysisClient(baseURL: URL(string: "http://gpu:8020/v1")!, model: "qwen")
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(client.request(messages: messages).httpBody)) as? [String: Any]
        )
        let sent = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(sent[2]["content"] as? String, "写着「禁止」。")
        let parts = try XCTUnwrap(sent[3]["content"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["image_url", "image_url", "text"])
        XCTAssertEqual((parts[0]["image_url"] as? [String: String])?["url"], "data:image/jpeg;base64,/9j/")
        XCTAssertEqual(parts[2]["text"] as? String, "读音呢？")
    }

    func testThinkingIsNotPartOfAnAnswer() {
        XCTAssertEqual(FollowUpFormat.visible("表示对比。\n"), "表示对比。")
        XCTAssertEqual(FollowUpFormat.visible("<think>\nは or が"), "")
        XCTAssertEqual(FollowUpFormat.visible("<think>\nは or が\n</think>\n\n表示对比。"), "表示对比。")
        XCTAssertEqual(FollowUpFormat.visible("「<think>」不是日语。"), "「<think>」不是日语。")
    }

    func testTheLLMsReadingsGoOverTheKanji() throws {
        let tokens = try XCTUnwrap(Furigana.annotate(sentence, words: words(events(from: answer, pieceLength: 50))))
        XCTAssertEqual(tokens.map(\.base), ["昨日", "は", "食", "べられなかった", "。"])
        XCTAssertEqual(tokens.map(\.reading), ["きのう", nil, "た", nil, nil])
        XCTAssertTrue(tokens[4].gluesToPrevious)
        XCTAssertTrue(tokens[3].continuesWord)
    }

    func testABreakdownThatIsNotTheSentenceIsNotUsedForReadings() {
        let all = words(events(from: answer, pieceLength: 50))
        XCTAssertNil(Furigana.annotate(sentence, words: Array(all.dropLast())))
        XCTAssertNil(Furigana.annotate(sentence, words: []))
        var romanized = all
        romanized[0].reading = "kinou"
        XCTAssertEqual(Furigana.annotate(sentence, words: romanized)?.first, RubyToken(base: "昨日"))
    }
}

/// The analyzer against a server that answers from a script.
@MainActor
final class FollowUpTests: XCTestCase {
    private var analyzer: SentenceAnalyzer!

    override func setUp() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedServer.self]
        var client = AnalysisClient(baseURL: URL(string: "http://gpu:8020/v1")!, model: "qwen")
        client.session = URLSession(configuration: configuration)
        analyzer = SentenceAnalyzer(makeClient: { client }, searchJisho: { try JishoStub.search($0) })
        JishoStub.reset()
        ScriptedServer.requests = []
        ScriptedServer.answers = []
        ScriptedServer.analyses = []
        ScriptedServer.entries = []
    }

    private func analyze(_ japanese: String, id: Int) async throws {
        ScriptedServer.analyses.append(#"{"zh": "译文"}"# + "\n" + #"{"w": "\#(japanese)", "r": "", "base": "\#(japanese)", "pos": "名词", "change": "", "meaning": "意思"}"#)
        analyzer.analyze(Caption(id: id, japanese: japanese, ruby: [], english: ""))
        try await settle()
        XCTAssertEqual(analyzer.analyses.last?.phase, .done)
    }

    private func settle() async throws {
        for _ in 0..<200 where analyzer.isBusy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func contents(ofRequest index: Int) throws -> [String] {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: ScriptedServer.requests[index]) as? [String: Any])
        return try XCTUnwrap(body["messages"] as? [[String: String]]).compactMap { $0["content"] }
    }

    func testQuestionsAreAnsweredInTurnAndGoWithTheSentence() async throws {
        analyzer.ask("   ")
        analyzer.ask("", images: [])
        XCTAssertTrue(analyzer.followUps.isEmpty)

        try await analyze("最初", id: 1)
        ScriptedServer.answers = ["第一个**回答**", "第二个回答"]
        analyzer.ask("  第一个问题\n")
        XCTAssertTrue(analyzer.isAnswering)
        XCTAssertFalse(analyzer.canAsk)
        try await settle()
        analyzer.ask("第二个问题")
        try await settle()
        XCTAssertEqual(analyzer.followUps.map(\.question), ["第一个问题", "第二个问题"])
        XCTAssertEqual(analyzer.followUps.map(\.answer), ["第一个**回答**", "第二个回答"])
        XCTAssertEqual(analyzer.followUps.map(\.id), [1, 2])

        let second = try contents(ofRequest: 2)
        XCTAssertEqual(second[1], "句子：最初")
        XCTAssertEqual(Array(second.dropFirst(3)), ["第一个问题", "第一个**回答**", "第二个问题"])

        // The next sentence joins the same conversation.
        try await analyze("次", id: 2)
        XCTAssertEqual(analyzer.followUps.count, 2)
        XCTAssertEqual(analyzer.thread.map(\.id), [0, 1, 2, 3])
        ScriptedServer.answers = ["第三个回答"]
        analyzer.ask("第三个问题")
        try await settle()
        let third = try contents(ofRequest: 4)
        XCTAssertEqual(third.count, 10)
        XCTAssertEqual(third[1], "句子：最初")
        XCTAssertEqual(third[7], "句子：次")
        XCTAssertEqual(third.last, "第三个问题")
    }

    func testGrammarIsAskedAsAQuestionAboutTheSelection() async throws {
        try await analyze("最初", id: 1)
        ScriptedServer.answers = ["て形"]
        analyzer.askAboutGrammar(" 食べて\n")
        try await settle()
        XCTAssertEqual(
            analyzer.followUps.map(\.question), [FollowUpFormat.grammarQuestion(about: "食べて", in: "最初")]
        )
        XCTAssertEqual(analyzer.followUps.first?.answer, "て形")
        let request = try contents(ofRequest: 1)
        XCTAssertEqual(request[1], "句子：最初")
        XCTAssertTrue(request.last!.contains("「食べて」"))

        // Selected under the first of two sentences, it names the first.
        try await analyze("次", id: 2)
        ScriptedServer.answers = ["名词"]
        analyzer.askAboutGrammar("最初", under: 0)
        try await settle()
        XCTAssertEqual(analyzer.followUps.last?.question, FollowUpFormat.grammarQuestion(about: "最初", in: "最初"))
    }

    func testAQuotedQuestionCarriesTheQuoteAndKeepsItOnRetry() async throws {
        // With no sentence yet, about none.
        analyzer.quote("食べて")
        XCTAssertEqual(analyzer.quote, Quote(text: "食べて", sentence: nil))

        try await analyze("最初", id: 1)
        try await analyze("次", id: 2)
        // Selected under the first sentence, it names the first.
        analyzer.quote(" 食べて\n", under: 0)
        let quote = try XCTUnwrap(analyzer.quote)
        XCTAssertEqual(quote, Quote(text: "食べて", sentence: "最初"))

        analyzer.ask("为什么用て？", quoting: quote)
        try await settle()
        XCTAssertEqual(analyzer.followUps.first?.question, "为什么用て？")
        XCTAssertEqual(analyzer.followUps.first?.quote, quote)
        let asked = FollowUpFormat.question("为什么用て？", quoting: quote)
        XCTAssertTrue(asked.contains("「食べて」") && asked.contains("「最初」") && asked.hasSuffix("为什么用て？"))
        XCTAssertNotNil(analyzer.followUps.first?.error)

        ScriptedServer.answers = ["连接"]
        analyzer.retryFollowUp()
        try await settle()
        XCTAssertEqual(analyzer.followUps.first?.quote, quote)
        XCTAssertEqual(try contents(ofRequest: 3).last, asked)

        // Asked about later, the earlier question goes with its quote.
        ScriptedServer.answers = ["好"]
        analyzer.ask("还有呢？")
        try await settle()
        let later = try contents(ofRequest: 4)
        XCTAssertEqual(Array(later.suffix(3)), [asked, "连接", "还有呢？"])
    }

    /// A picture of the panel with a quote over the field, and a quoted
    /// question answered above it.
    func testPanelShowsTheQuote() async throws {
        try await analyze("最初", id: 1)
        ScriptedServer.answers = ["**て形**表示连接。"]
        analyzer.quote("食べて", under: 0)
        analyzer.ask("为什么用て？", quoting: analyzer.quote)
        try await settle()
        analyzer.quote("表示连接", under: 2)
        analyzer.draft = "还有别的用法吗？"
        let panel = SidePanel()
        panel.show(.analysis)
        let window = TestScreen.window(width: 480, height: 520)
        window.contentView = NSHostingView(rootView: SidePanelView()
            .environment(analyzer).environment(panel).environment(JishoBrowser())
            .frame(width: 480, height: 520)
            .background(Color.black)
            .preferredColorScheme(.dark))
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(nanoseconds: 500_000_000)
        if let dir = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"], let view = window.contentView,
           let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: "\(dir)/quote-panel.png"))
        }
        XCTAssertEqual(analyzer.quote?.text, "表示连接")
    }

    func testAPictureCanBeAskedAboutBeforeAnySentence() async throws {
        let picture = PastedImage(jpeg: Data([0xFF, 0xD8, 0xFF]), width: 1, height: 1)
        ScriptedServer.answers = ["写着「禁止」。"]
        analyzer.ask("", images: [picture])
        XCTAssertEqual(analyzer.thread.count, 1)
        try await settle()
        XCTAssertEqual(analyzer.followUps.map(\.answer), ["写着「禁止」。"])
        XCTAssertEqual(analyzer.followUps.first?.images, [picture])
        XCTAssertEqual(analyzer.followUps.first?.question, "")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: ScriptedServer.requests[0]) as? [String: Any])
        let last = try XCTUnwrap((body["messages"] as? [[String: Any]])?.last)
        XCTAssertEqual((last["content"] as? [[String: Any]])?.map { $0["type"] as? String }, ["image_url", "text"])

        // With no sentence in the thread, a selection in the answer is its own.
        analyzer.lookUpOnJisho("禁止", under: 0)
        try await settle()
        XCTAssertEqual(analyzer.lookups.first?.sentence, "禁止")
        analyzer.quote("禁止", under: 0)
        XCTAssertEqual(analyzer.quote, Quote(text: "禁止", sentence: nil))
        XCTAssertTrue(FollowUpFormat.question("?", quoting: analyzer.quote).hasPrefix("我引用这一段"))
        analyzer.quote = nil
        ScriptedServer.answers = ["名词"]
        analyzer.askAboutGrammar("禁止", under: 0)
        try await settle()
        XCTAssertEqual(analyzer.followUps.last?.question, FollowUpFormat.grammarQuestion(about: "禁止", in: nil))
    }

    func testAFailedQuestionCanBeAskedAgain() async throws {
        try await analyze("最初", id: 1)
        analyzer.ask("问题")
        try await settle()
        XCTAssertNotNil(analyzer.followUps.first?.error)
        XCTAssertTrue(analyzer.canAsk)

        ScriptedServer.answers = ["回答"]
        analyzer.retryFollowUp()
        try await settle()
        XCTAssertEqual(analyzer.followUps.map(\.answer), ["回答"])
        XCTAssertNil(analyzer.followUps[0].error)
        XCTAssertEqual(try contents(ofRequest: 2).last, "问题")
    }

    func testAQuestionWaitsForTheSentenceBeingAnalyzed() async throws {
        try await analyze("最初", id: 1)
        ScriptedServer.analyses = [#"{"zh": "译文"}"#]
        analyzer.analyze(Caption(id: 2, japanese: "次", ruby: [], english: ""))
        XCTAssertFalse(analyzer.canAsk)
        try await settle()
        XCTAssertTrue(analyzer.canAsk)
    }

    func testAnotherSentenceDoesNotStopTheAnswer() async throws {
        try await analyze("最初", id: 1)
        ScriptedServer.answers = ["回答"]
        analyzer.ask("问题")
        try await analyze("次", id: 2)
        XCTAssertEqual(analyzer.followUps.map(\.answer), ["回答"])
        XCTAssertEqual(analyzer.analyses.map(\.sentence), ["最初", "次"])
    }

    func testACaptionAnalyzedBeforeIsShownNotAnalyzedAgain() async throws {
        try await analyze("最初", id: 1)
        try await analyze("次", id: 2)
        XCTAssertEqual(analyzer.revealed, SentenceAnalyzer.Reveal(id: 1, serial: 2))
        analyzer.analyze(Caption(id: 1, japanese: "最初", ruby: [], english: ""))
        XCTAssertEqual(analyzer.revealed, SentenceAnalyzer.Reveal(id: 0, serial: 3))
        XCTAssertFalse(analyzer.isBusy)
        analyzer.analyze(Caption(id: 1, japanese: "最初", ruby: [], english: ""))
        XCTAssertEqual(analyzer.revealed, SentenceAnalyzer.Reveal(id: 0, serial: 4))
        XCTAssertEqual(analyzer.analyses.count, 2)
        XCTAssertEqual(ScriptedServer.requests.count, 2)
        XCTAssertTrue(analyzer.hasAnalyzed(Caption(id: 2, japanese: "次", ruby: [], english: "")))
        XCTAssertFalse(analyzer.hasAnalyzed(Caption(id: 3, japanese: "次", ruby: [], english: "")))
    }

    func testASelectionIsAnalyzedOnItsOwn() async throws {
        try await analyze("最初の文", id: 1)
        ScriptedServer.analyses.append(#"{"zh": "译文"}"#)
        analyzer.analyze(selection: " 最初 \n")
        try await settle()
        XCTAssertEqual(analyzer.analyses.map(\.sentence), ["最初の文", "最初"])
        XCTAssertEqual(analyzer.analyses.map(\.captionID), [1, nil])
        XCTAssertEqual(analyzer.analyses.last?.phase, .done)
        XCTAssertEqual(analyzer.revealed, SentenceAnalyzer.Reveal(id: 1, serial: 2))
        XCTAssertTrue(try XCTUnwrap(contents(ofRequest: 1).last).contains("最初"))
        XCTAssertFalse(try XCTUnwrap(contents(ofRequest: 1).last).contains("最初の文"), "only the selection is sent")

        // The same text again is shown, not analyzed again.
        analyzer.analyze(selection: "最初")
        XCTAssertEqual(analyzer.revealed, SentenceAnalyzer.Reveal(id: 1, serial: 3))
        XCTAssertFalse(analyzer.isBusy)
        XCTAssertEqual(ScriptedServer.requests.count, 2)

        analyzer.analyze(selection: "  ")
        XCTAssertEqual(analyzer.analyses.count, 2)
    }

    func testASelectionOfAWholeSentenceLeavesItsCaptionUnmarked() async throws {
        ScriptedServer.analyses.append(#"{"zh": "译文"}"#)
        analyzer.analyze(selection: "最初")
        try await settle()
        XCTAssertFalse(analyzer.hasAnalyzed(Caption(id: 1, japanese: "最初", ruby: [], english: "")))
        // The caption's own button adds the sentence as the caption's.
        try await analyze("最初", id: 1)
        XCTAssertEqual(analyzer.analyses.map(\.captionID), [nil, 1])
    }

    func testAFailedSentenceIsAnalyzedAgainInItsPlace() async throws {
        analyzer.analyze(Caption(id: 1, japanese: "最初", ruby: [], english: ""))
        try await settle()
        guard case .failed = analyzer.analyses.first?.phase else { return XCTFail("should have failed") }
        try await analyze("次", id: 2)
        ScriptedServer.analyses = [#"{"zh": "译文"}"#]
        analyzer.analyze(Caption(id: 1, japanese: "最初", ruby: [], english: ""))
        try await settle()
        XCTAssertEqual(analyzer.analyses.map(\.phase), [.done, .done])
        XCTAssertEqual(analyzer.analyses.map(\.sentence), ["最初", "次"])
    }

    func testAnAnalysisStoppedBeforeItsFirstLineGoes() async throws {
        try await analyze("最初", id: 1)
        analyzer.analyze(Caption(id: 2, japanese: "次", ruby: [], english: ""))
        analyzer.cancel()
        XCTAssertEqual(analyzer.analyses.map(\.sentence), ["最初"])
        XCTAssertTrue(analyzer.canAsk)
    }

    func testClearingStartsOver() async throws {
        try await analyze("最初", id: 1)
        ScriptedServer.answers = ["回答"]
        analyzer.ask("问题")
        try await settle()
        analyzer.clear()
        XCTAssertTrue(analyzer.thread.isEmpty)
        try await analyze("次", id: 2)
        ScriptedServer.answers = ["回答"]
        analyzer.ask("问题")
        try await settle()
        let request = try contents(ofRequest: 3)
        XCTAssertEqual(request.count, 4)
        XCTAssertFalse(request.joined().contains("最初"))
    }
}

extension FollowUpTests {
    private static let entry = #"{"head": "最初", "r": "さいしょ", "tags": []}"# + "\n"
        + #"{"pos": "名词", "def": "最初；起初", "here": true}"#

    private static func jishoEntry(_ headword: String) -> DictionaryEntry {
        DictionaryEntry(
            id: 0, headword: headword, reading: "さいしょ", tags: [Jisho.commonTag, "JLPT N4"],
            senses: [Sense(id: 0, partOfSpeech: "Noun, Adverbial noun", definition: "beginning; outset")]
        )
    }

    func testJishoLookupsGoIntoTheThreadAndAlongWithLaterQuestions() async throws {
        try await analyze("最初", id: 1)
        JishoStub.results = ["最初": [Self.jishoEntry("最初")]]
        analyzer.lookUpOnJisho(" 最初\n")
        XCTAssertEqual(analyzer.lookingUp, 1)
        try await settle()
        XCTAssertEqual(JishoStub.searched, ["最初"])
        XCTAssertEqual(analyzer.lookups.map(\.source), [.jisho])
        XCTAssertEqual(analyzer.lookups[0].entries.map(\.headword), ["最初"])
        XCTAssertEqual(analyzer.lookups[0].sentence, "最初")
        // Nothing of it went to the LLM.
        XCTAssertEqual(ScriptedServer.requests.count, 1)

        ScriptedServer.answers = ["回答一", "回答二"]
        analyzer.ask("问题一")
        try await settle()
        analyzer.ask("问题二")
        try await settle()
        XCTAssertEqual(analyzer.thread.map(\.id), [0, 1, 2, 3])

        // jisho.org's entry goes ahead of the question after it, in its
        // place in the thread, and with it again in the next request.
        let reference = try XCTUnwrap(analyzer.lookups[0].reference)
        XCTAssertTrue(reference.contains("「最初」"))
        XCTAssertTrue(reference.contains("最初【さいしょ】（Common word, JLPT N4）"))
        XCTAssertTrue(reference.contains("1. [Noun, Adverbial noun] beginning; outset"))
        XCTAssertEqual(try contents(ofRequest: 1).last, reference + "\n\n问题一")
        let second = try contents(ofRequest: 2)
        XCTAssertEqual(second.dropFirst(), ["句子：最初", second[2], reference + "\n\n问题一", "回答一", "问题二"])
        XCTAssertTrue(second[0].contains("jisho.org"))
    }

    func testInflectionsGoIntoTheThreadAndAlongWithLaterQuestions() async throws {
        try await analyze("照る", id: 1)
        let entry = DictionaryEntry(
            id: 0, headword: "照る", reading: "てる",
            senses: [Sense(id: 0, partOfSpeech: "Godan verb with 'ru' ending, Intransitive verb", definition: "to shine")]
        )
        JishoStub.results = ["照った": [entry]]
        analyzer.lookUpOnJisho("照った")
        try await settle()
        analyzer.showInflections(of: entry, from: 1)
        XCTAssertEqual(analyzer.thread.map(\.id), [0, 1, 2])
        let shown = try XCTUnwrap(analyzer.lookups.last)
        XCTAssertEqual(shown.text, "照る")
        XCTAssertEqual(shown.sentence, "照る")
        XCTAssertEqual(shown.inflections?.rows.first?.negative.text, "照らない")
        XCTAssertEqual(analyzer.revealed?.id, 2)

        // Asked for again, it is turned to rather than added.
        analyzer.showInflections(of: entry, from: 1)
        XCTAssertEqual(analyzer.lookups.count, 2)

        ScriptedServer.answers = ["回答"]
        analyzer.ask("问题")
        try await settle()
        let question = try XCTUnwrap(try contents(ofRequest: 1).last)
        XCTAssertTrue(question.contains("jisho.org 查了「照った」"))
        XCTAssertTrue(question.contains("Past：照った｜照らなかった"))
        XCTAssertTrue(question.hasSuffix("问题"))

        // Nothing for a word jisho.org has no table for.
        analyzer.showInflections(of: DictionaryEntry(id: 0, headword: "猫", reading: "ねこ"), from: 1)
        XCTAssertEqual(analyzer.lookups.count, 2)
    }

    func testAJishoLookupGoesWithTheSentenceItIsUnder() async throws {
        try await analyze("最初", id: 1)
        try await analyze("次", id: 2)
        // The two sentences are items 0 and 1.
        analyzer.lookUpOnJisho("甲", under: 0)
        try await settle()
        analyzer.lookUpOnJisho("乙", under: 5)
        try await settle()
        analyzer.lookUpOnJisho("丙")
        try await settle()
        XCTAssertEqual(analyzer.lookups.map(\.sentence), ["最初", "次", "次"])
        XCTAssertEqual(JishoStub.searched, ["甲", "乙", "丙"])
    }

    /// A caption's Jisho button: the thread needs no sentence for it, and
    /// what is selected in the entry is about the caption's, not about one
    /// analyzed before.
    func testACaptionsSelectionIsLookedUpInTheThreadWithItsOwnSentence() async throws {
        JishoStub.results = ["甲": [Self.jishoEntry("甲")]]
        analyzer.lookUpOnJisho(" \n", selectedIn: "甲の文")
        XCTAssertTrue(analyzer.thread.isEmpty)
        analyzer.lookUpOnJisho(" 甲\n", selectedIn: "甲の文")
        XCTAssertEqual(analyzer.revealed?.id, 0)
        try await settle()
        XCTAssertEqual(JishoStub.searched, ["甲"])
        XCTAssertEqual(analyzer.lookups[0].entries.map(\.headword), ["甲"])
        XCTAssertTrue(ScriptedServer.requests.isEmpty)

        try await analyze("最初", id: 1)
        analyzer.lookUpOnJisho("乙", selectedIn: "乙の文")
        try await settle()
        analyzer.lookUpOnJisho("丙", under: 2)
        try await settle()
        analyzer.quote("beginning", under: 0)
        XCTAssertEqual(analyzer.quote?.sentence, "甲の文")
        XCTAssertEqual(analyzer.lookups.map(\.sentence), ["甲の文", "乙の文", "乙の文"])

        // jisho.org's entry goes with the questions after it.
        ScriptedServer.answers = ["回答"]
        analyzer.ask("问题")
        try await settle()
        let request = try contents(ofRequest: 1).joined(separator: "\n")
        XCTAssertTrue(request.contains(try XCTUnwrap(analyzer.lookups[0].reference)))
    }

    func testWhatJishoDoesNotHaveStaysOutOfTheQuestions() async throws {
        try await analyze("最初", id: 1)
        analyzer.lookUpOnJisho("无")
        try await settle()
        XCTAssertTrue(analyzer.lookups[0].isEmpty)
        XCTAssertNil(analyzer.lookups[0].error)
        XCTAssertNil(analyzer.lookups[0].reference)
        ScriptedServer.answers = ["回答"]
        analyzer.ask("问题")
        try await settle()
        XCTAssertEqual(try contents(ofRequest: 1).last, "问题")
    }

    func testAFailedJishoLookupCanBeRetried() async throws {
        try await analyze("最初", id: 1)
        JishoStub.failing = true
        analyzer.lookUpOnJisho("最初")
        try await settle()
        XCTAssertNotNil(analyzer.lookups.first?.error)

        JishoStub.failing = false
        JishoStub.results = ["最初": [Self.jishoEntry("最初")]]
        analyzer.retryLookup(1)
        try await settle()
        XCTAssertEqual(analyzer.lookups.count, 1)
        XCTAssertEqual(analyzer.lookups[0].source, .jisho)
        XCTAssertNil(analyzer.lookups[0].error)
        XCTAssertEqual(analyzer.lookups[0].entries.map(\.headword), ["最初"])
    }

    /// The phone's word menu: the LLM writes the entry, which stays out of
    /// the questions.
    func testTheLLMsEntryGoesWithItsSentenceAndNotWithQuestions() async throws {
        try await analyze("最初", id: 1)
        ScriptedServer.entries = [Self.entry + "\n" + #"{"grammar": "名词", "explain": "…"}"#]
        analyzer.lookUp("最初", in: "最初の日")
        try await settle()
        XCTAssertEqual(analyzer.lookups[0].source, .llm)
        XCTAssertEqual(analyzer.lookups[0].entries.first?.senses.map(\.definition), ["最初；起初"])
        XCTAssertEqual(analyzer.lookups[0].grammar.map(\.form), ["名词"])
        XCTAssertEqual(try contents(ofRequest: 1), [LookupFormat.instructions, "句子：最初の日\n选中的文字：最初"])
        XCTAssertNil(analyzer.lookups[0].reference)

        ScriptedServer.answers = ["回答"]
        analyzer.ask("问题")
        try await settle()
        XCTAssertFalse(try contents(ofRequest: 2).joined().contains("最初；起初"))
    }

    func testAFailedLookupCanBeRetried() async throws {
        try await analyze("最初", id: 1)
        ScriptedServer.entries = ["好的，以下是词条。"]
        analyzer.lookUp("最初", in: "最初")
        try await settle()
        XCTAssertNotNil(analyzer.lookups.first?.error)

        ScriptedServer.entries = [Self.entry]
        analyzer.retryLookup(1)
        try await settle()
        XCTAssertEqual(analyzer.lookups.count, 1)
        XCTAssertNil(analyzer.lookups[0].error)
        XCTAssertEqual(analyzer.lookups[0].entries.map(\.headword), ["最初"])
    }

    func testTheNextLookupStopsTheOneBeingWritten() async throws {
        try await analyze("最初", id: 1)
        ScriptedServer.entries = [Self.entry, Self.entry]
        analyzer.lookUp("最", in: "最初")
        analyzer.lookUp("初", in: "最初")
        XCTAssertEqual(analyzer.lookingUp, 2)
        try await settle()
        XCTAssertNil(analyzer.lookups[0].error)
        XCTAssertEqual(analyzer.lookups[1].entries.count, 1)
    }
}

/// jisho.org's search, answered from `results`: no entry for anything else,
/// and an error while `failing`.
private enum JishoStub {
    private static let lock = NSLock()
    private static var _results: [String: [DictionaryEntry]] = [:]
    private static var _searched: [String] = []
    private static var _failing = false

    static var results: [String: [DictionaryEntry]] {
        get { lock.withLock { _results } }
        set { lock.withLock { _results = newValue } }
    }
    static var searched: [String] { lock.withLock { _searched } }
    static var failing: Bool {
        get { lock.withLock { _failing } }
        set { lock.withLock { _failing = newValue } }
    }

    static func reset() {
        lock.withLock {
            _results = [:]
            _searched = []
            _failing = false
        }
    }

    static func search(_ text: String) throws -> [DictionaryEntry] {
        try lock.withLock {
            _searched.append(text)
            if _failing { throw Jisho.SearchError.badStatus(503) }
            return _results[text] ?? []
        }
    }
}

extension FollowUpTests {
    /// The panel shows the sentence just added even when it wasn't there to
    /// see it added: it was on the Jisho tab, and comes back as a new scroll
    /// view, which would start at the top, at the first sentence.
    func testTheNewestSentenceIsInViewAfterComingBackFromJisho() async throws {
        let panel = SidePanel()
        panel.show(.analysis)
        let window = TestScreen.window(width: 480, height: 360)
        window.contentView = NSHostingView(rootView: SidePanelView()
            .environment(analyzer).environment(panel).environment(JishoBrowser())
            .frame(width: 480, height: 360)
            .background(Color.black))
        window.orderFrontRegardless()
        defer { window.close() }

        // Tall enough to fill the panel on its own.
        let rows = (1...12).map { #"{"w": "語\#($0)", "r": "ご", "base": "語", "pos": "名词", "change": "", "meaning": "词"}"# }
        ScriptedServer.analyses = [([#"{"zh": "第一句的译文"}"#] + rows).joined(separator: "\n")]
        analyzer.analyze(Caption(id: 1, japanese: "最初", ruby: [], english: ""))
        try await settle()
        pump()
        panel.show(.jisho)
        pump()
        ScriptedServer.analyses = [#"{"zh": "第二句的译文"}"#]
        analyzer.analyze(Caption(id: 2, japanese: "次", ruby: [], english: ""))
        panel.show(.analysis)
        try await settle()
        pump()

        func text(_ string: String) throws -> NSTextView {
            func textViews(in view: NSView) -> [NSTextView] {
                ((view as? NSTextView).map { [$0] } ?? []) + view.subviews.flatMap(textViews)
            }
            let view = try XCTUnwrap(window.contentView)
            return try XCTUnwrap(TestScreen.wait { textViews(in: view).first { $0.string == string } }, string)
        }
        // Where in the window, since the scroll view clips without the text
        // views knowing.
        let bounds = try XCTUnwrap(window.contentView).bounds
        func isShown(_ string: String) throws -> Bool {
            let view = try text(string)
            return bounds.contains(view.convert(view.bounds, to: nil))
        }
        XCTAssertTrue(try isShown("第二句的译文"))
        XCTAssertFalse(try isShown("第一句的译文"))
    }

    private func pump() {
        while let event = NSApp.nextEvent(
            matching: .any, until: Date().addingTimeInterval(0.2), inMode: .default, dequeue: true
        ) {
            NSApp.sendEvent(event)
        }
    }
}

/// Answers each request with the next of `answers`, streamed the way an
/// OpenAI-compatible server does; HTTP 500 once they run out. An analysis, a
/// lookup and a question draw from separate scripts: a cancelled question may or may not
/// reach the server before the analysis that replaced it, and must not be able
/// to take its answer.
private final class ScriptedServer: URLProtocol {
    private static let lock = NSLock()
    private static var _requests: [Data] = []
    private static var _answers: [String] = []
    private static var _analyses: [String] = []
    private static var _entries: [String] = []

    static var requests: [Data] {
        get { lock.withLock { _requests } }
        set { lock.withLock { _requests = newValue } }
    }
    static var answers: [String] {
        get { lock.withLock { _answers } }
        set { lock.withLock { _answers = newValue } }
    }
    static var analyses: [String] {
        get { lock.withLock { _analyses } }
        set { lock.withLock { _analyses = newValue } }
    }

    static var entries: [String] {
        get { lock.withLock { _entries } }
        set { lock.withLock { _entries = newValue } }
    }

    private static func take(for body: Data) -> String? {
        lock.withLock {
            _requests.append(body)
            let text = String(decoding: body, as: UTF8.self)
            // JSON escapes what is not ASCII, or may. Only the lookup's
            // instructions name this field; a question may name jisho.org.
            let isLookup = text.contains("ex_zh")
            if isLookup {
                return _entries.isEmpty ? nil : _entries.removeFirst()
            }
            if text.contains("JSON") {
                return _analyses.isEmpty ? nil : _analyses.removeFirst()
            }
            return _answers.isEmpty ? nil : _answers.removeFirst()
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // URLSession hands a protocol the body as a stream.
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(buffer, count: count)
            }
        }
        let answer = Self.take(for: body)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: answer == nil ? 500 : 200, httpVersion: nil,
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for piece in (answer ?? "").map(String.init) {
            let chunk = try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": piece]]]])
            client?.urlProtocol(self, didLoad: Data("data: ".utf8) + chunk + Data("\n\n".utf8))
        }
        client?.urlProtocol(self, didLoad: Data("data: [DONE]\n\n".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// The panel as it is drawn, fed by the real server when there is one:
///
///     TEST_RUNNER_ANALYSIS_URL=http://gpu:8020/v1 TEST_RUNNER_ANALYSIS_MODEL=qwen3.8-27b \
///     TEST_RUNNER_SNAPSHOT_DIR=/tmp xcodebuild test ... -only-testing:LiveTransTests/AnalysisPanelTests
@MainActor
final class AnalysisPanelTests: XCTestCase {
    func testPanelShowsTheAnalysisOfACaption() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["ANALYSIS_URL"], let url = URL(string: address),
              let model = environment["ANALYSIS_MODEL"]
        else { throw XCTSkip("no LLM server given") }

        let analyzer = SentenceAnalyzer { AnalysisClient(baseURL: url, model: model) }
        let panel = SidePanel()
        panel.show(.analysis)
        let window = TestScreen.window(width: 640, height: 720)
        window.contentView = NSHostingView(rootView: SidePanelView()
            .environment(analyzer).environment(panel).environment(JishoBrowser())
            .frame(width: 640, height: 720)
            .background(Color.black)
            .preferredColorScheme(.dark))
        window.orderFrontRegardless()
        defer { window.close() }

        let japanese = "このラーメンは辛くて、全部食べられなかったんだよね。"
        // The tokenizer can't tell spicy from painful.
        XCTAssertTrue(Furigana.annotate(japanese).contains(RubyToken(base: "辛", reading: "つら")))
        analyzer.analyze(Caption(id: 7, japanese: japanese, ruby: Furigana.annotate(japanese), english: ""))
        XCTAssertEqual(analyzer.analyses.last?.phase, .running)
        var snappedPartial = false
        for _ in 0..<600 where analyzer.analyzing != nil {
            try await Task.sleep(nanoseconds: 100_000_000)
            if !snappedPartial, (analyzer.analyses.last?.words.count ?? 0) >= 3 {
                snappedPartial = true
                snapshot(window, "analysis-streaming")
            }
        }
        let analysis = try XCTUnwrap(analyzer.analyses.last)
        XCTAssertEqual(analysis.phase, .done)
        XCTAssertFalse(analysis.chinese.isEmpty)
        XCTAssertEqual(analysis.words.map(\.surface).joined(), japanese)
        XCTAssertTrue(analysis.ruby.contains(RubyToken(base: "辛", reading: "から")))
        try await Task.sleep(nanoseconds: 300_000_000)
        snapshot(window, "analysis-done")

        // Select the word in its row of the table, as a drag over it would,
        // and click the button that comes up over it.
        func textViews(in view: NSView) -> [NSTextView] {
            ((view as? NSTextView).map { [$0] } ?? []) + view.subviews.flatMap(textViews)
        }
        let content = try XCTUnwrap(window.contentView)
        let cell = try XCTUnwrap(
            TestScreen.wait { textViews(in: content).first { $0.string == "食べられなかった" } }, "no cell for the word"
        )
        window.makeFirstResponder(cell)
        cell.setSelectedRange(NSRange(location: 0, length: cell.string.utf16.count))
        try await Task.sleep(nanoseconds: 300_000_000)
        snapshot(window, "lookup-selected")
        let frame = cell.convert(cell.bounds, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: frame.midX - 20, y: frame.maxY + 17), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            )), atStart: false)
        }
        while let event = NSApp.nextEvent(
            matching: .any, until: Date().addingTimeInterval(0.1), inMode: .default, dequeue: true
        ) {
            NSApp.sendEvent(event)
        }
        XCTAssertNotNil(analyzer.lookingUp)
        for _ in 0..<600 where analyzer.lookingUp != nil {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let lookup = try XCTUnwrap(analyzer.lookups.first)
        XCTAssertEqual(lookup.text, "食べられなかった")
        XCTAssertNil(lookup.error)
        XCTAssertEqual(lookup.entries.first?.headword, "食べる")
        XCTAssertFalse(lookup.grammar.isEmpty)
        try await Task.sleep(nanoseconds: 600_000_000)
        snapshot(window, "lookup-done")

        analyzer.ask("「辛くて」的て在这里是什么用法？能换成「辛いから」吗？")
        XCTAssertTrue(analyzer.isAnswering)
        var snappedAnswer = false
        for _ in 0..<600 where analyzer.isAnswering {
            try await Task.sleep(nanoseconds: 100_000_000)
            if !snappedAnswer, (analyzer.followUps.last?.answer.count ?? 0) >= 40 {
                snappedAnswer = true
                snapshot(window, "follow-up-streaming")
            }
        }
        let first = try XCTUnwrap(analyzer.followUps.first)
        XCTAssertNil(first.error)
        XCTAssertFalse(first.answer.isEmpty)
        try await Task.sleep(nanoseconds: 600_000_000)
        snapshot(window, "follow-up-done")

        // Only makes sense to a model that was sent the first question.
        analyzer.ask("把你刚才说的「辛いから」那种说法用到整句里，重写一遍。")
        for _ in 0..<600 where analyzer.isAnswering {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(analyzer.followUps.count, 2)
        XCTAssertTrue(analyzer.followUps[1].answer.contains("から"))
        try await Task.sleep(nanoseconds: 600_000_000)
        snapshot(window, "follow-up-second")

        // The next sentence goes under the first, in the same conversation.
        let next = "でも、スープは最後まで飲んだ。"
        analyzer.analyze(Caption(id: 8, japanese: next, ruby: Furigana.annotate(next), english: ""))
        for _ in 0..<600 where analyzer.analyzing != nil {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(analyzer.analyses.map(\.phase), [.done, .done])
        try await Task.sleep(nanoseconds: 600_000_000)
        snapshot(window, "second-sentence")

        // Only makes sense to a model that was sent both sentences.
        analyzer.ask("这句和上一句是什么关系？上一句没吃完的是什么？")
        for _ in 0..<600 where analyzer.isAnswering {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let third = try XCTUnwrap(analyzer.followUps.last)
        XCTAssertNil(third.error)
        XCTAssertTrue(third.answer.contains("ラーメン") || third.answer.contains("拉面"), third.answer)
        try await Task.sleep(nanoseconds: 600_000_000)
        snapshot(window, "follow-up-across-sentences")

        // The first sentence is still there, above.
        analyzer.analyze(Caption(id: 7, japanese: japanese, ruby: [], english: ""))
        try await Task.sleep(nanoseconds: 800_000_000)
        snapshot(window, "first-sentence-revealed")
    }

    private func snapshot(_ window: NSWindow, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"], let view = window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }
}
