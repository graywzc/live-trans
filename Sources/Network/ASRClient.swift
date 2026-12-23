import Foundation

struct ServerHealth: Decodable, Equatable {
    var status: String?
    var asr: String?
    var device: String?
    var translationBackend: String?
    var ollamaModel: String?
    /// The server can fetch a video's audio ahead and caption it.
    var prefetch: Bool?
    /// The language it translates into; a server that doesn't say, English.
    var target: String?

    var translatesInto: ServerConfig.Target {
        target.flatMap(ServerConfig.Target.init(rawValue:)) ?? .english
    }

    enum CodingKeys: String, CodingKey {
        case status, asr, device, prefetch, target
        case translationBackend = "translation_backend"
        case ollamaModel = "ollama_model"
    }
}

/// How far a pre-fetch has got, and its lines from `since` on.
struct PrefetchStatus: Decodable, Equatable {
    var state: String
    var error: String?
    var duration: Double?
    /// Where in the video the job began. A server that can only begin at
    /// the top doesn't say.
    var start: Double?
    var fetched: Double
    var ready: Double
    var count: Int
    var lines: [CaptionPair]
    /// The step a dev job runs on its own, and up to where in the video
    /// it has looked.
    var step: String?
    var analysed: Double?
    /// Up to where in the video a dev job has heard the words.
    var worded: Double?
    /// Whether a dev job's words have been re-timed by the aligner, and
    /// whether its speakers have been told apart.
    var aligned: Bool?
    var speakers: Bool?
    /// Up to where in the video the speakers are told apart so far, a
    /// section at a time while the audio comes, and the stretch being told
    /// now ([start, end]).
    var spoken: Double?
    var telling: [Double]?
    /// Up to where in the video the captions are cut where the speaker
    /// changes; a server from before says nothing. The section being cut
    /// now ([start, end]), when one is.
    var cut: Double?
    var cutting: [Double]?
    /// The stretches the captions are made over, in the order of the
    /// video: from its start, and from each place it was played ahead of
    /// them. A server from before says nothing.
    var stretches: [CaptionStretch]?
    /// Whether a dev job's audio came from the host's cache of it.
    var cached: Bool?
    /// Whether the audio is still being fetched. A server that does not
    /// say keeps nothing of a fetch it was stopped in.
    var fetching: Bool?
    /// A dev job's captions, made as production would with its step's
    /// speech finder: "running", "done", or "failed: <why>".
    var captions: String?
    /// How many texts the other recognizers have given a dev job's
    /// captions so far.
    var others: Int?
    /// What the host holds of a dev job's video for the phone: "none",
    /// "running", "done" or "failed: <why>", and seconds of it so far.
    /// Whether the other recognizers are done, translated too; a server
    /// from before says nothing.
    var othersReady: Bool?
    /// The video's folder on the host, what its picks are kept under.
    var video: String?
    var bundle: String?
    var bundleFetched: Double?
    /// Where the phone fetches the host's bundles, the dev cache served on
    /// the tailnet by the host itself, or why it could not be served.
    var bundleURL: String?
    var bundleServeError: String?
    /// What the host is busy with for the job right now ("Audio download",
    /// "k2 captioning", "Speaker detection"), in the order begun. A server
    /// that does not say leaves it nil.
    var running: [String]?

    enum CodingKeys: String, CodingKey {
        case state, error, duration, start, fetched, ready, count, lines, step, analysed, worded, aligned, speakers
        case cached, fetching, captions, others, video, bundle, running, spoken, telling, cut, cutting, stretches
        case othersReady = "others_ready"
        case bundleFetched = "bundle_fetched"
        case bundleURL = "bundle_url"
        case bundleServeError = "bundle_serve_error"
    }
}

/// A stretch of the video the host makes the captions over from its start
/// on, as it does the whole video from the top: the first from there, each
/// other from where the video was played ahead of them. Where it begins and
/// where the next does (nil: to the end), and up to where its captions,
/// its speakers and its speaker cuts are made, in seconds of the video.
struct CaptionStretch: Decodable, Equatable {
    var start: Double
    var end: Double?
    var ready: Double
    var spoken: Double
    var cut: Double
}

/// A dev job's caption heard again by the other recognizers, to set beside
/// its own text: the caption's times, and each one's text once it is in.
struct OtherHearing: Decodable, Equatable {
    var start: Double
    var end: Double
    /// k2's, when the caption is another recognizer's.
    var k2: String?
    var nemo: String?
    var qwen: String?
    /// Each one's translation, once it is in.
    var k2English: String?
    var nemoEnglish: String?
    var qwenEnglish: String?
    /// Those that failed on the batch the caption was heard in: nothing of
    /// theirs is to come there.
    var missed: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case start, end, k2, nemo, qwen, missed
        case k2English = "k2_en"
        case nemoEnglish = "nemo_en"
        case qwenEnglish = "qwen_en"
    }

    typealias Shown = (label: String, text: KeyPath<OtherHearing, String?>, english: KeyPath<OtherHearing, String?>)

    /// The recognizers heard after the captions, with the names they are
    /// shown by: the lanes of their progress.
    static let shown: [Shown] = [("nemo", \.nemo, \.nemoEnglish), ("qwen", \.qwen, \.qwenEnglish)]

    /// Every recognizer that can stand beside a caption, in the order shown:
    /// k2 too, when the caption is nemo's or qwen's.
    static let versions: [Shown] = [("k2", \.k2, \.k2English)] + shown
}

/// A word nemo-v2 heard over a dev job's audio (a character, as it has
/// no times of its own and the aligner times each): sent as
/// [start, end, text].
struct HeardWord: Decodable, Equatable {
    var start: Double
    var end: Double
    var text: String

    init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }

    init(from decoder: Decoder) throws {
        var fields = try decoder.unkeyedContainer()
        start = try fields.decode(Double.self)
        end = try fields.decode(Double.self)
        text = try fields.decode(String.self)
    }

    var range: ClosedRange<Double> { start...max(start, end) }
}

/// A stretch one speaker holds, as DiariZen tells the voices apart: sent
/// as [start, end, "S1"], the speakers named by how much they speak.
struct SpeakerTurn: Decodable, Equatable {
    var start: Double
    var end: Double
    var speaker: String

    init(start: Double, end: Double, speaker: String) {
        self.start = start
        self.end = end
        self.speaker = speaker
    }

    init(from decoder: Decoder) throws {
        var fields = try decoder.unkeyedContainer()
        start = try fields.decode(Double.self)
        end = try fields.decode(Double.self)
        speaker = try fields.decode(String.self)
    }

    var range: ClosedRange<Double> { start...max(start, end) }
}

/// What a dev job's step has found so far.
struct StepFindings: Decodable, Equatable {
    var step: String?
    var analysed: Double
    /// Where the speech is, as [start, end] pairs in seconds of the video.
    var speech: [[Double]]
    /// The steps with FireRedVAD in them only: where it hears singing, and music with
    /// neither singing nor speech, by kind ("singing", "music"), as pairs.
    var events: [String: [[Double]]]?
    /// The words nemo-v2 alone hears over the audio, and up to where;
    /// whether their times are the aligner's.
    var words: [HeardWord]?
    var worded: Double?
    var aligned: Bool?
    /// Who speaks when, as DiariZen tells the voices apart.
    var speakers: [SpeakerTurn]?
    /// The captions heard again by the other recognizers.
    var others: [OtherHearing]?

    var stretches: [ClosedRange<Double>] { Self.ranges(speech) }

    var soundEvents: DevPipeline.SoundEvents {
        DevPipeline.SoundEvents(singing: Self.ranges(events?["singing"] ?? []), music: Self.ranges(events?["music"] ?? []))
    }

    private static func ranges(_ pairs: [[Double]]) -> [ClosedRange<Double>] {
        pairs.compactMap { $0.count == 2 && $0[0] <= $0[1] ? $0[0]...$0[1] : nil }
    }
}

/// A line of an episode's official subtitles, read off the video and kept
/// on the host, for dev mode to set beside the captions; in seconds of the
/// video.
struct ReferenceLine: Decodable, Equatable {
    var start: Double
    var end: Double
    var text: String
}

struct CaptionPair: Decodable, Equatable {
    var ja: String
    var en: String
    /// Where the sentence starts and ends in the audio sent, in seconds,
    /// when the server could place its words.
    var start: Double?
    var end: Double?
    /// The recognizer whose text this is, when the host hears with three.
    var heardBy: String?
    /// k2's line, sent ahead of the one chosen of the three: shown until
    /// the batch it is in settles.
    var draft: Bool? = nil
    /// False where fewer than two of the three heard the stretch alike.
    var agreed: Bool? = nil
    /// Not a caption but [from, to] in the video: the early lines there
    /// give way to the lines after it.
    var settles: [Double]? = nil

    enum CodingKeys: String, CodingKey {
        case ja, en, start, end, draft, agreed, settles
        case heardBy = "heard_by"
    }
}

struct Transcription: Equatable {
    var japanese: String
    /// One sentence per pair.
    var lines: [CaptionPair]
}

/// Client for server/asr_server.py.
struct ASRClient {
    enum ClientError: LocalizedError {
        case server(String)
        case badStatus(Int)

        /// The server knows no such job: one from before it was started, or
        /// one it let go to make room.
        var isNoSuchJob: Bool {
            if case .server("no such job") = self { true } else { false }
        }

        var errorDescription: String? {
            switch self {
            case .server(let message): "GPU server error: \(message)"
            case .badStatus(let code): "GPU server returned HTTP \(code)"
            }
        }
    }

    let baseURL: URL
    /// Ephemeral: the shared session writes every response to a cache on
    /// disk, captions included.
    var session = URLSession(configuration: .ephemeral)

    func health(timeout: TimeInterval = 5) async -> ServerHealth? {
        var request = URLRequest(url: baseURL.appending(path: "health"))
        request.timeoutInterval = timeout
        guard
            let (data, response) = try? await session.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200
        else {
            return nil
        }
        return try? JSONDecoder().decode(ServerHealth.self, from: data)
    }

    /// Send PCM s16le mono 16 kHz upstream. Throws on transport failure so the
    /// caller can retry. `prompt` is text said just before, which Whisper
    /// reads before listening.
    func transcribe(pcm: Data, beamSize: Int, translate: Bool, prompt: String? = nil) async throws -> Transcription {
        let request = Self.transcribeRequest(
            baseURL: baseURL, beamSize: beamSize, translate: translate, prompt: prompt
        )
        let (data, response) = try await session.upload(for: request, from: pcm)
        return try Self.decodeTranscription(
            data, statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0
        )
    }

    /// Start fetching a video's audio from `start` seconds in, ahead of the
    /// viewer. Returns the job. With `step`, the job runs that step of the
    /// pipeline alone over the whole of the audio, making no captions.
    func startPrefetch(
        url: String?, page: String, headers: [String: String], duration: Double?, start: Double = 0,
        step: String? = nil, title: String? = nil, keep: Bool = true
    ) async throws -> String {
        var request = URLRequest(url: baseURL.appending(path: "prefetch"))
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["url": url ?? "", "page": page, "headers": headers, "start": start]
        if let duration { body["duration"] = duration }
        if let step { body["step"] = step }
        if let title, !title.isEmpty { body["title"] = title }
        // Incognito's: the host keeps nothing of the video.
        if !keep { body["keep"] = false }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        struct Payload: Decodable { var job: String?; var error: String? }
        let payload = try Self.decode(Payload.self, from: data, statusCode: response)
        guard let job = payload.job else { throw ClientError.server(payload.error ?? "no job") }
        return job
    }

    func prefetchStatus(job: String, since: Int) async throws -> PrefetchStatus {
        var components = URLComponents(url: baseURL.appending(path: "prefetch/\(job)"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "since", value: String(since))]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        return try Self.decode(PrefetchStatus.self, from: data, statusCode: response)
    }

    /// What a dev job's step has found so far.
    /// The official subtitles of the episode at `page`, when the host has
    /// them; empty when it has none, or is a server from before.
    func reference(page: String) async -> [ReferenceLine] {
        struct Lines: Decodable { var lines: [ReferenceLine] }
        var components = URLComponents(url: baseURL.appending(path: "reference"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "page", value: page)]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 10
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(Lines.self, from: data)
        else { return [] }
        return decoded.lines
    }

    func stepFindings(job: String) async throws -> StepFindings {
        var request = URLRequest(url: baseURL.appending(path: "prefetch/\(job)/speech"))
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        return try Self.decode(StepFindings.self, from: data, statusCode: response)
    }

    /// The job's fetched audio from `start` to `end` of the video, as a WAV
    /// file; the server gives at most a couple of minutes at once.
    func prefetchAudio(job: String, from start: Double, to end: Double) async throws -> Data {
        var components = URLComponents(url: baseURL.appending(path: "prefetch/\(job)/audio"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "from", value: String(start)), URLQueryItem(name: "to", value: String(end)),
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            if let message = (try? JSONDecoder().decode(ServerFailure.self, from: data))?.error {
                throw ClientError.server(message)
            }
            throw ClientError.badStatus(code)
        }
        return data
    }

    /// Empties the host's cache of videos fetched and findings made in dev
    /// mode, or only the video at `page`, or with `bundleOnly` only what
    /// that one holds for the phone; how many videos it held.
    func clearDevCache(page: String? = nil, bundleOnly: Bool = false) async throws -> Int {
        let request = Self.clearDevCacheRequest(baseURL: baseURL, page: page, bundleOnly: bundleOnly)
        let (data, response) = try await session.data(for: request)
        struct Payload: Decodable { var cleared: Int }
        return try Self.decode(Payload.self, from: data, statusCode: response).cleared
    }

    static func clearDevCacheRequest(baseURL: URL, page: String?, bundleOnly: Bool) -> URLRequest {
        var components = URLComponents(url: baseURL.appending(path: "devcache/clear"), resolvingAgainstBaseURL: false)!
        if let page {
            components.queryItems = [URLQueryItem(name: "page", value: page)]
            if bundleOnly { components.queryItems?.append(URLQueryItem(name: "bundle", value: "1")) }
        }
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        return request
    }

    /// Has the host keep a dev job's video for the phone, with its
    /// captions, beside the audio in its cache; `title` is for the phone's
    /// list. The host's word on it ("running"); a job it will not keep
    /// (captions not at the end yet, say) is a server error with why.
    /// Has the host keep the job's video for the phone, with `title` for
    /// the phone's list and, when known, the media playing on the page
    /// now and its length, which the host takes in place of the job's own.
    func keepForPhone(job: String, title: String?, url: String? = nil, duration: Double? = nil) async throws -> String {
        let request = Self.keepForPhoneRequest(baseURL: baseURL, job: job, title: title, url: url, duration: duration)
        let (data, response) = try await session.data(for: request)
        struct Payload: Decodable { var bundle: String }
        return try Self.decode(Payload.self, from: data, statusCode: response).bundle
    }

    static func keepForPhoneRequest(baseURL: URL, job: String, title: String?, url: String? = nil, duration: Double? = nil)
        -> URLRequest
    {
        var request = URLRequest(url: baseURL.appending(path: "prefetch/\(job)/bundle"))
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["title": title ?? ""]
        if let url { body["url"] = url }
        if let duration { body["duration"] = duration }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    func stopPrefetch(job: String) async {
        var request = URLRequest(url: baseURL.appending(path: "prefetch/\(job)/stop"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        _ = try? await session.data(for: request)
    }

    /// Holds the job's transcription, or lets it go on; the audio keeps
    /// being fetched either way.
    func setPrefetch(job: String, paused: Bool) async throws {
        var request = URLRequest(url: baseURL.appending(path: "prefetch/\(job)/\(paused ? "pause" : "resume")"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        let (data, response) = try await session.data(for: request)
        struct Payload: Decodable { var state: String? }
        _ = try Self.decode(Payload.self, from: data, statusCode: response)
    }

    /// The video was played from `seconds`: whether the host makes the
    /// job's captions on from there, which it does only where it has the
    /// audio and they are well behind. A server from before answers 404,
    /// which throws.
    func jumpPrefetch(job: String, to seconds: Double) async throws -> Bool {
        var request = URLRequest(url: baseURL.appending(path: "prefetch/\(job)/jump"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["at": seconds])
        let (data, response) = try await session.data(for: request)
        struct Payload: Decodable { var jumped: Bool }
        return try Self.decode(Payload.self, from: data, statusCode: response).jumped
    }

    /// The server's log from line `since` on. A server from before it kept
    /// one answers 404, which throws.
    func events(since: Int) async throws -> HostEvents {
        var components = URLComponents(url: baseURL.appending(path: "events"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "since", value: String(since))]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 5
        let (data, response) = try await session.data(for: request)
        return try Self.decode(HostEvents.self, from: data, statusCode: response)
    }

    private struct ServerFailure: Decodable { var error: String? }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data, statusCode response: URLResponse) throws -> T {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code != 200 {
            if let message = (try? JSONDecoder().decode(ServerFailure.self, from: data))?.error {
                throw ClientError.server(message)
            }
            throw ClientError.badStatus(code)
        }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ClientError.badStatus(code)
        }
    }

    /// Ask the server to exit and release the GPU now rather than waiting out
    /// its idle timeout.
    func shutdown() async {
        var request = URLRequest(url: baseURL.appending(path: "shutdown"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        _ = try? await session.data(for: request)
    }

    static func transcribeRequest(baseURL: URL, beamSize: Int, translate: Bool, prompt: String?) -> URLRequest {
        var components = URLComponents(
            url: baseURL.appending(path: "transcribe"), resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "beam_size", value: String(beamSize)),
            URLQueryItem(name: "translate", value: translate ? "1" : "0"),
        ]
        if let prompt, !prompt.isEmpty {
            components.queryItems?.append(URLQueryItem(name: "prompt", value: prompt))
            // Foundation leaves "+" as is, which a query parser reads as a
            // space.
            components.percentEncodedQuery = components.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B")
        }
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        return request
    }

    static func decodeTranscription(_ data: Data, statusCode: Int) throws -> Transcription {
        struct Payload: Decodable {
            var ja: String?
            var en: String?
            var lines: [CaptionPair]?
            var error: String?
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw ClientError.badStatus(statusCode)
        }
        if let error = payload.error {
            throw ClientError.server(error)
        }
        guard statusCode == 200 else {
            throw ClientError.badStatus(statusCode)
        }
        let japanese = payload.ja ?? ""
        // A server predating sentence splitting sends one pair for the segment.
        let lines = payload.lines
            ?? (japanese.isEmpty ? [] : [CaptionPair(ja: japanese, en: payload.en ?? "")])
        return Transcription(japanese: japanese, lines: lines)
    }
}
