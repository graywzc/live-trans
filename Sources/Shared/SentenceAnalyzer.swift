import Foundation
import Observation

/// One turn of a chat request. A turn with pictures sends them as OpenAI's
/// content parts, the pictures before the text; one without, as plain text,
/// which every server takes.
struct ChatMessage: Equatable {
    let role: String
    let content: String
    var images: [PastedImage] = []

    static func system(_ content: String) -> ChatMessage { ChatMessage(role: "system", content: content) }
    static func user(_ content: String, images: [PastedImage] = []) -> ChatMessage {
        ChatMessage(role: "user", content: content, images: images)
    }
    static func assistant(_ content: String) -> ChatMessage { ChatMessage(role: "assistant", content: content) }

    var json: [String: Any] {
        guard !images.isEmpty else { return ["role": role, "content": content] }
        var parts: [[String: Any]] = images.map {
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\($0.jpeg.base64EncodedString())"]]
        }
        if !content.isEmpty {
            parts.append(["type": "text", "text": content])
        }
        return ["role": role, "content": parts]
    }
}

/// A picture pasted into the question field, as the JPEG it is sent as,
/// with its size in pixels. Like the rest of the thread, it is only ever in
/// memory.
struct PastedImage: Equatable, Identifiable {
    let id = UUID()
    let jpeg: Data
    let width: Int
    let height: Int
}

/// An OpenAI-compatible chat endpoint (vLLM, llama.cpp, ollama's /v1), called
/// directly from the app.
///
/// Nothing about an analysis is remembered on the server. A request carries
/// the instructions and the one sentence; for a follow-up question, what the
/// panel is showing: the sentences analyzed, the questions about them and
/// the jisho.org entries looked up; for the phone's lookup, the selected
/// text and its sentence. It goes to the
/// inference server itself, not through an agent or a memory
/// layer in front of one; and the session keeps no cache or cookies.
struct AnalysisClient {
    enum ClientError: LocalizedError {
        case badStatus(Int, String)

        var errorDescription: String? {
            switch self {
            case .badStatus(let code, let body):
                "The LLM server returned HTTP \(code)\(body.isEmpty ? "" : ": \(body)")"
            }
        }
    }

    /// `http://host:8020/v1`, as OpenAI clients take it.
    let baseURL: URL
    let model: String
    var session = URLSession(configuration: .ephemeral)

    func request(for sentence: String) -> URLRequest {
        request(messages: [.system(AnalysisFormat.instructions), .user(sentence)])
    }

    func request(messages: [ChatMessage]) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: "chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": model,
            "stream": true,
            "temperature": 0,
            // A thinking model would reason for a minute before the first row.
            // vLLM reads this; servers that don't know the field ignore it.
            "chat_template_kwargs": ["enable_thinking": false],
            "messages": messages.map(\.json),
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    func analyze(_ sentence: String) -> AsyncThrowingStream<AnalysisEvent, Error> {
        var parser = AnalysisStreamParser()
        return stream(request(for: sentence)) { parser.consume(content: $0) } atEnd: { parser.finish() }
    }

    /// A dictionary entry for text selected while reading the sentence.
    func lookUp(_ text: String, in sentence: String) -> AsyncThrowingStream<LookupEvent, Error> {
        var parser = LookupStreamParser()
        return stream(request(messages: LookupFormat.messages(lookingUp: text, in: sentence))) {
            parser.consume(content: $0)
        } atEnd: { parser.finish() }
    }

    /// The answer to a follow-up question, in the pieces it is generated in.
    func answer(_ messages: [ChatMessage]) -> AsyncThrowingStream<String, Error> {
        stream(request(messages: messages)) { [$0] } atEnd: { [] }
    }

    private func stream<Output>(
        _ request: URLRequest,
        each: @escaping (String) -> [Output], atEnd: @escaping () -> [Output]
    ) -> AsyncThrowingStream<Output, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var body = ""
                        for try await line in bytes.lines where body.count < 300 {
                            body += line
                        }
                        throw ClientError.badStatus(status, body)
                    }
                    for try await line in bytes.lines {
                        guard let content = ChatStream.content(ofLine: line) else { continue }
                        each(content).forEach { continuation.yield($0) }
                    }
                    atEnd().forEach { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// The sentences analyzed in the side panel, one after another, with the
/// questions asked about them and the selections looked up in them in
/// between: one thread, and one conversation for the questions. It lasts
/// until it is cleared or the app quits, and is never written anywhere.
@MainActor
@Observable
final class SentenceAnalyzer {
    private(set) var analyses: [Analysis] = []
    private(set) var followUps: [FollowUp] = []
    private(set) var isAnswering = false
    private(set) var lookups: [Lookup] = []
    /// The analysis being written.
    private(set) var analyzing: Int?
    /// The lookup whose entry is being written.
    private(set) var lookingUp: Int?
    /// The item to have in view: the one last added, or a caption analyzed
    /// before, clicked again. Kept here for the view to go back to when it
    /// comes back, from the Jisho tab or a closed panel, having missed it.
    private(set) var revealed: Reveal?
    /// The question being typed. Here rather than in the view, which is gone
    /// while the panel shows Jisho: looking a word up doesn't lose the question.
    var draft = ""
    /// What the question being typed is about, quoted from the panel.
    var quote: Quote?
    /// Pictures pasted into the question field, to go with the question.
    var draftImages: [PastedImage] = []

    struct Reveal: Equatable {
        let id: Int
        /// Tells a second request for the same item from the first.
        let serial: Int
    }

    /// A question waits its turn: for the answer before it, and for a
    /// sentence being analyzed, which it may be about. It needs no sentence
    /// before it: it may be about a pasted picture.
    var canAsk: Bool {
        analyzing == nil && !isAnswering
    }

    /// Everything in the panel, in the order it was asked for.
    enum ThreadItem: Identifiable {
        case analysis(Analysis)
        case followUp(FollowUp)
        case lookup(Lookup)

        var id: Int {
            switch self {
            case .analysis(let analysis): analysis.id
            case .followUp(let followUp): followUp.id
            case .lookup(let lookup): lookup.id
            }
        }
    }

    var thread: [ThreadItem] {
        (analyses.map(ThreadItem.analysis) + followUps.map(ThreadItem.followUp) + lookups.map(ThreadItem.lookup))
            .sorted { $0.id < $1.id }
    }

    /// Analyses, questions and lookups are numbered in one sequence: their
    /// place in the thread.
    private var nextID = 0
    private var analysisTask: Task<Void, Never>?
    /// An answer doesn't stop for the next sentence: it was asked with the
    /// thread as it stood.
    private var answerTask: Task<Void, Never>?
    /// A lookup doesn't wait for the analysis or an answer to finish, nor
    /// they for it.
    private var lookupTask: Task<Void, Never>?
    private let makeClient: () -> AnalysisClient?
    private let searchJisho: (String) async throws -> [DictionaryEntry]

    init(
        makeClient: @escaping () -> AnalysisClient? = { AppSettings.analysisClient },
        searchJisho: @escaping (String) async throws -> [DictionaryEntry] = { try await Jisho.search($0) }
    ) {
        self.makeClient = makeClient
        self.searchJisho = searchJisho
    }

    /// Whether the caption's sentence is in the thread.
    func hasAnalyzed(_ caption: Caption) -> Bool {
        analyses.contains { $0.captionID == caption.id }
    }

    /// Adds the caption's sentence to the thread, or, if it is there already,
    /// brings it into view, running it again if it didn't get anywhere.
    func analyze(_ caption: Caption) {
        analyze(caption.japanese, captionID: caption.id, ruby: caption.ruby) { $0.captionID == caption.id }
    }

    /// The same for a part of a caption, selected in it: taken apart on its
    /// own, as a sentence is. The same text selected again is the same item,
    /// whichever caption it was selected in.
    func analyze(selection text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        analyze(text, captionID: nil, ruby: Furigana.annotate(text)) { $0.captionID == nil && $0.sentence == text }
    }

    private func analyze(_ sentence: String, captionID: Int?, ruby: [RubyToken], isSame: (Analysis) -> Bool) {
        if let existing = analyses.first(where: isSame) {
            switch existing.phase {
            case .failed, .unconfigured: run(existing.id)
            case .running, .done: break
            }
            reveal(existing.id)
            return
        }
        let id = nextID
        nextID += 1
        analyses.append(Analysis(id: id, captionID: captionID, sentence: sentence, tokenizerRuby: ruby))
        reveal(id)
        run(id)
    }

    private func reveal(_ id: Int) {
        revealed = Reveal(id: id, serial: (revealed?.serial ?? 0) + 1)
    }

    /// Run a sentence again: after a failure, or a change in Settings.
    func retry(_ id: Int) {
        guard analyses.contains(where: { $0.id == id }) else { return }
        run(id)
    }

    /// One analysis at a time; the next one stops the one before.
    private func run(_ id: Int) {
        stopAnalysis()
        guard let client = makeClient() else {
            update(id) { $0.phase = .unconfigured }
            return
        }
        guard let sentence = analyses.first(where: { $0.id == id })?.sentence else { return }
        update(id) {
            $0.chinese = ""
            $0.words = []
            $0.phase = .running
        }
        analyzing = id
        analysisTask = Task {
            do {
                for try await event in client.analyze(sentence) {
                    guard !Task.isCancelled else { return }
                    update(id) {
                        switch event {
                        case .translation(let text): $0.chinese = text
                        case .word(let word): $0.words.append(word)
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                update(id) {
                    $0.phase = $0.isEmpty ? .failed("The LLM's answer was not in the expected format.") : .done
                }
            } catch {
                guard !Task.isCancelled else { return }
                update(id) { $0.phase = .failed(error.localizedDescription) }
            }
            analyzing = nil
        }
    }

    /// What has arrived of it stays; an analysis that had nothing yet goes.
    private func stopAnalysis() {
        analysisTask?.cancel()
        analysisTask = nil
        guard let id = analyzing else { return }
        analyzing = nil
        if analyses.first(where: { $0.id == id })?.isEmpty == true {
            analyses.removeAll { $0.id == id }
        } else {
            update(id) { $0.phase = .done }
        }
    }

    private func update(_ id: Int, _ change: (inout Analysis) -> Void) {
        guard let index = analyses.firstIndex(where: { $0.id == id }) else { return }
        change(&analyses[index])
    }

    /// Ask about the sentences, or about pictures pasted in, with or without
    /// words. The request carries the thread as it stands: every analysis,
    /// and the earlier questions, their quotes and pictures included, with
    /// their answers.
    func ask(_ question: String, quoting quote: Quote? = nil, images: [PastedImage] = []) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAsk, !question.isEmpty || !images.isEmpty else { return }
        let followUp = FollowUp(id: nextID, question: question, quote: quote, images: images)
        let messages = FollowUpFormat.messages(asking: followUp.prompt, images: images, after: thread)
        let index = followUps.count
        followUps.append(followUp)
        reveal(nextID)
        nextID += 1
        guard let client = makeClient() else {
            followUps[index].error = "No LLM server is set in Settings."
            return
        }
        isAnswering = true
        answerTask = Task {
            do {
                for try await piece in client.answer(messages) {
                    // A cancelled question may no longer be there to answer.
                    guard !Task.isCancelled else { return }
                    followUps[index].raw += piece
                }
                guard !Task.isCancelled else { return }
                if followUps[index].answer.isEmpty {
                    followUps[index].error = "The LLM gave no answer."
                }
            } catch {
                guard !Task.isCancelled else { return }
                followUps[index].error = error.localizedDescription
            }
            isAnswering = false
        }
    }

    /// Ask how text selected in the panel works grammatically in the sentence
    /// it is under (see `lookUp`). A question like any other, so the answer
    /// is there to ask further about.
    func askAboutGrammar(_ text: String, under itemID: Int? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        ask(FollowUpFormat.grammarQuestion(about: text, in: sentence(under: itemID)))
    }

    /// Quote text selected in the panel for the next question, which is
    /// about it as said under the sentence (see `lookUp`). It takes the
    /// place of the quote before. With no sentence in the thread, only
    /// questions about pictures, it is about none.
    func quote(_ text: String, under itemID: Int? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        quote = Quote(text: text, sentence: sentence(under: itemID))
    }

    /// Ask the last question again, after it failed.
    func retryFollowUp() {
        guard !isAnswering, let last = followUps.last, last.error != nil else { return }
        followUps.removeLast()
        ask(last.question, quoting: last.quote, images: last.images)
    }

    /// Look up text selected in the panel on jisho.org: a word, a
    /// conjugated form, a phrase. jisho.org gets the text alone; the sentence
    /// it was in, or was under (that of the analysis at or before `itemID`,
    /// the newest without one), is kept with the entries, which go at the end
    /// of the thread and, being a dictionary's, along with later questions;
    /// with no sentence in the thread, only questions about pictures, the
    /// selection is its own. One lookup at a time; the one before keeps what
    /// it has.
    func lookUpOnJisho(_ text: String, under itemID: Int? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lookUpOnJisho(text, in: sentence(under: itemID) ?? text)
    }

    /// The same for text selected in a caption, whose sentence may not be in
    /// the thread, which may also be empty.
    func lookUpOnJisho(_ text: String, selectedIn sentence: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lookUpOnJisho(text, in: sentence)
    }

    private func lookUpOnJisho(_ text: String, in sentence: String) {
        lookupTask?.cancel()
        let id = nextID
        nextID += 1
        lookups.append(Lookup(id: id, text: text, sentence: sentence, source: .jisho))
        reveal(id)
        lookingUp = id
        lookupTask = Task {
            do {
                let entries = try await searchJisho(text)
                guard !Task.isCancelled else { return }
                updateLookup(id) { $0.entries = entries }
            } catch {
                guard !Task.isCancelled else { return }
                updateLookup(id) { $0.error = error.localizedDescription }
            }
            lookingUp = nil
        }
    }

    /// A lookup's own, which may be of a caption that is not in the thread;
    /// for another item, that of the analysis at or before it, the newest
    /// without one.
    private func sentence(under itemID: Int?) -> String? {
        if let lookup = lookups.first(where: { $0.id == itemID }), !lookup.sentence.isEmpty { return lookup.sentence }
        return (analyses.last { $0.id <= itemID ?? .max } ?? analyses.first)?.sentence
    }

    /// Have the LLM write an entry for `text` as said in `sentence`, with
    /// its grammar: the phone's long press on a word of a caption that may
    /// not be in the thread.
    func lookUp(_ text: String, in sentence: String) {
        lookupTask?.cancel()
        let id = nextID
        nextID += 1
        lookups.append(Lookup(id: id, text: text, sentence: sentence))
        reveal(id)
        guard let client = makeClient() else {
            lookups[lookups.count - 1].error = "No LLM server is set in Settings."
            lookingUp = nil
            return
        }
        lookingUp = id
        lookupTask = Task {
            do {
                for try await event in client.lookUp(text, in: sentence) {
                    guard !Task.isCancelled else { return }
                    updateLookup(id) { $0.apply(event) }
                }
                guard !Task.isCancelled else { return }
                updateLookup(id) { if $0.isEmpty { $0.error = "The LLM's answer was not in the expected format." } }
            } catch {
                guard !Task.isCancelled else { return }
                updateLookup(id) { $0.error = error.localizedDescription }
            }
            lookingUp = nil
        }
    }

    /// By id: a lookup that failed earlier may be retried, and so taken out
    /// from under this one, while this one is being written.
    private func updateLookup(_ id: Int, _ change: (inout Lookup) -> Void) {
        guard let index = lookups.firstIndex(where: { $0.id == id }) else { return }
        change(&lookups[index])
    }

    /// Look the same text up again, after it failed.
    /// jisho.org's inflection table for a word of a jisho.org entry, at the
    /// end of the thread like a lookup, and like one along with the
    /// questions after it. Made here, by jisho.org's rules: nothing to wait
    /// for. The same table asked for again is turned to, not added twice.
    func showInflections(of entry: DictionaryEntry, from lookupID: Int) {
        guard let table = InflectionTable(entry: entry) else { return }
        if let shown = lookups.first(where: { $0.inflections == table }) {
            reveal(shown.id)
            return
        }
        let sentence = lookups.first { $0.id == lookupID }?.sentence ?? ""
        let id = nextID
        nextID += 1
        lookups.append(Lookup(id: id, text: table.word, sentence: sentence, source: .jisho, inflections: table))
        reveal(id)
    }

    func retryLookup(_ id: Int) {
        guard let index = lookups.firstIndex(where: { $0.id == id }), lookups[index].error != nil else { return }
        let lookup = lookups.remove(at: index)
        switch lookup.source {
        case .jisho: lookUpOnJisho(lookup.text, in: lookup.sentence)
        case .llm: lookUp(lookup.text, in: lookup.sentence)
        }
    }

    /// Anything being written: an analysis, an answer, an entry.
    var isBusy: Bool {
        analyzing != nil || isAnswering || lookingUp != nil
    }

    /// Stops the requests, which also stops the generation on the server.
    /// What has arrived so far stays.
    func cancel() {
        stopAnalysis()
        answerTask?.cancel()
        answerTask = nil
        isAnswering = false
        lookupTask?.cancel()
        lookupTask = nil
        lookingUp = nil
    }

    /// Starts over: the questions that come next go without the sentences so
    /// far, which also keeps the requests from growing without end.
    func clear() {
        cancel()
        analyses = []
        followUps = []
        lookups = []
        quote = nil
        revealed = nil
        nextID = 0
    }
}
