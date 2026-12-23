import AVFoundation
import Observation

/// Runs the pipeline: audio -> VAD -> utterances -> GPU server -> captions.
///
/// Everything here is on the main actor. The per-frame work is a 480-sample
/// RMS thirty times a second, and the slow parts (network) suspend rather than
/// block, so there is nothing worth the locking a background pipeline needs.
@MainActor
@Observable
final class CaptionEngine {
    enum Status: Equatable {
        case idle
        case connecting(String)
        case listening(String)
        case reconnecting
        case failed(String)
    }

    private(set) var status: Status = .idle {
        didSet {
            if status != oldValue { print("status: \(status)") }
        }
    }
    private(set) var captions: [Caption] = []
    /// Told when captions fetched ahead were put among the others, or early
    /// ones among them replaced: the one being played may be another now.
    @ObservationIgnored var onCaptionsPlaced: (@MainActor () -> Void)?
    private(set) var partialText = ""
    private(set) var inputLevel: Float = 0
    private(set) var speechThreshold: Float = 0
    private(set) var isSpeaking = false
    /// Utterances spoken whose captions have not come back yet.
    private(set) var awaited = 0

    /// Where the video is at a given time, asked as each utterance starts so
    /// its captions can take the video back to it.
    var videoClock: (@MainActor (Date) async -> VideoMoment?)?
    /// Whether a stretch of the video has its captions fetched ahead, in
    /// which case what is heard live of it adds nothing.
    var isPrefetched: (@MainActor (VideoMoment) -> Bool)?
    /// The server, while captioning, for fetching ahead through it.
    private(set) var client: ASRClient?
    private(set) var serverCanPrefetch = false

    /// Whether the Mac's own audio is heard (BlackHole, or a microphone),
    /// with the sound output routed for it. Off in dev mode, where the host
    /// fetches the video by itself and nothing on the Mac needs to listen:
    /// no input is opened and the output is left alone, so nothing can fight
    /// the Mac over it. Changed while captioning, the audio is started or
    /// stopped and the server kept.
    /// Whether the server it starts keeps a log: in dev mode.
    var keepsServerLog: @MainActor () -> Bool = { true }
    var listensToMac = true {
        didSet {
            // Before the server is reached, run() does as this says once it is.
            guard listensToMac != oldValue, isRunning, let client else { return }
            if listensToMac { startListening(client: client) } else { stopListening() }
        }
    }

    var isRunning: Bool {
        switch status {
        case .idle, .failed: false
        case .connecting, .listening, .reconnecting: true
        }
    }

    private static let remoteRetries = 4
    private static let remoteRetryDelay: UInt64 = 2_000_000_000
    /// Whisper's own default: the gains past it are small, and the caption
    /// would otherwise lag the video. Partials stay at 1, being a preview.
    static let liveBeamSize = 5
    /// A sentence heard again has no one waiting on it.
    static let replayBeamSize = 10
    /// How many earlier captions a re-hearing's transcription is told
    /// about, so a name or a term heard before is heard the same way again.
    static let replayContextCaptions = 2
    /// A correction keeps at least this share of the original's characters,
    /// in order. Hearing the sentence again changes a word or two; a line
    /// with nothing of the original in it was heard from somewhere else.
    static let replayMinimumResemblance = 0.4
    /// Lines heard over at least this share of a caption's stretch of the
    /// video are that caption heard again. Heard over less, but mostly
    /// inside it, they are a fragment of it.
    static let rehearingMinimumCover = 0.5
    /// Lines of a caption's own, mostly inside it, heard over at least
    /// this share of its stretch are trusted however little they resemble
    /// it: what was heard over the whole of it is what was said there, and
    /// a caption wrong from the start can only be put right by something
    /// that resembles it less than a correction would. A line fused with a
    /// neighbour's is not its own: it must keep the caption's words.
    static let rehearingFullCover = 0.9

    private var session: ServerSession?
    private var sessionConfig: ServerConfig?
    /// The server kept on by a Stop that holds the host (Incognito's, with
    /// a job to go on with), its heartbeat beating: Start takes it up again
    /// and the job goes on, and quitting releases it. Nothing is kept
    /// there but in the server's memory.
    private var heldSession: ServerSession?
    private var heldConfig: ServerConfig?
    /// Its client, for the held job, until Start has the server again.
    private(set) var heldClient: ASRClient?
    var isHoldingHost: Bool { heldSession != nil || heldClient != nil }
    private var source: AudioSource?
    private let outputRouter = OutputRouter()
    private var runTask: Task<Void, Never>?
    /// Hearing the Mac's audio, while `listensToMac`.
    private var listenTask: Task<Void, Never>?
    private var finalWorker: Task<Void, Never>?
    private var partialTask: Task<Void, Never>?
    private var finals: AsyncStream<(id: Int, audio: Data)>.Continuation?
    private var serverLabel = "GPU"

    private var vad = VoiceActivityDetector()
    private var segmenter = UtteranceSegmenter()
    private var frameCount = 0
    private var nextCaptionID = 0
    /// Partials belong to the utterance being spoken. Once that utterance's
    /// final has landed, a late partial for it must not overwrite the screen.
    private var partialUtterance = -1
    private var settledUtterance = -1
    private var utteranceMoments: [Int: Task<VideoMoment?, Never>] = [:]
    /// The same, once Chrome has answered, for the partials to check.
    private var resolvedMoments: [Int: VideoMoment] = [:]
    /// Held while captioning so the display doesn't sleep under the captions.
    private var activity: NSObjectProtocol?

    func start() {
        guard !isRunning else { return }
        runTask = Task { await run() }
    }

    /// Stop captioning and release the GPU, or, `keepingHost`, keep the
    /// server running for Start to take up again. Returns the task doing
    /// the release, for a caller (quitting) that has to wait for it.
    @discardableResult
    func stop(keepingHost: Bool = false) -> Task<Void, Never> {
        runTask?.cancel()
        listenTask?.cancel()
        finalWorker?.cancel()
        partialTask?.cancel()
        runTask = nil
        listenTask = nil
        finalWorker = nil
        partialTask = nil
        finals?.finish()
        finals = nil
        utteranceMoments = [:]
        resolvedMoments = [:]
        source?.stop()
        source = nil
        outputRouter.restore()
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
        activity = nil

        partialText = ""
        isSpeaking = false
        awaited = 0
        inputLevel = 0
        status = .idle

        let session = self.session
        self.session = nil
        let kept = client
        client = nil
        serverCanPrefetch = false
        if keepingHost, let session, let kept {
            heldSession = session
            heldConfig = sessionConfig
            heldClient = kept
            return Task {}
        }
        let held = heldSession
        heldSession = nil
        heldConfig = nil
        heldClient = nil
        return Task {
            await session?.stop()
            await held?.stop()
        }
    }

    /// Captions fetched ahead, put among the others by where in the video
    /// they are; at a line that settles a stretch, the early lines in it
    /// taken out first (see `settled`).
    func add(_ lines: [CaptionPair], tabID: Int, url: String) {
        var pending: [CaptionPair] = []
        for line in lines {
            if let settles = line.settles, settles.count == 2 {
                insert(pending, tabID: tabID, url: url)
                pending = []
                captions = Self.settled(captions, from: settles[0], to: settles[1], url: url)
            } else {
                pending.append(line)
            }
        }
        insert(pending, tabID: tabID, url: url)
        onCaptionsPlaced?()
    }

    /// `captions` without the early ones of `url` whose middle lies in
    /// `from`...`to`: those the lines of the batch after them stand for,
    /// whatever they say.
    nonisolated static func settled(_ captions: [Caption], from: Double, to: Double, url: String) -> [Caption] {
        captions.filter { caption in
            guard caption.isDraft, let moment = caption.moment, moment.url == url else { return true }
            let middle = (moment.seconds + (moment.end ?? moment.seconds)) / 2
            return middle < from - 0.05 || middle > to + 0.05
        }
    }

    private func insert(_ lines: [CaptionPair], tabID: Int, url: String) {
        let captions = lines.compactMap { line -> Caption? in
            guard !line.ja.isEmpty, let start = line.start, let end = line.end else { return nil }
            var moment = VideoMoment(tabID: tabID, url: url, seconds: start)
            moment.end = end
            var caption = makeCaption(japanese: line.ja, english: line.en, moment: moment)
            caption.heardBy = line.heardBy
            caption.isDraft = line.draft ?? false
            caption.isAgreed = line.agreed ?? true
            return caption
        }
        guard !captions.isEmpty else { return }
        self.captions = Self.merge(captions, into: self.captions, prompt: "")
    }

    private func makeCaption(japanese: String, english: String, moment: VideoMoment?) -> Caption {
        defer { nextCaptionID += 1 }
        return Caption(
            id: nextCaptionID, japanese: japanese, ruby: Furigana.annotate(japanese), english: english, moment: moment
        )
    }

    func clear() {
        captions = []
    }

    /// Another video's captions in place of those shown.
    func show(_ captions: [Caption]) {
        self.captions = captions
        partialText = ""
        onCaptionsPlaced?()
    }

    /// A server that is up put in place without starting one, for tests.
    func attach(_ client: ASRClient) {
        self.client = client
        serverCanPrefetch = true
        status = .listening("test")
    }

    private func run() async {
        if listensToMac, makeSource() is InputDeviceSource {
            status = .connecting("Checking audio input…")
            guard await Self.mayHearInput() else {
                status = .failed(Self.inputAccessOff)
                return
            }
        }

        var config = AppSettings.serverConfig
        config.keepsLog = keepsServerLog()
        // The server a Stop kept, when it is the one asked for.
        let session: ServerSession
        if let held = heldSession, heldConfig == config {
            session = held
        } else {
            if let held = heldSession {
                await held.stop()
                heldClient = nil
            }
            session = ServerSession(config: config)
        }
        heldSession = nil
        heldConfig = nil
        self.session = session
        sessionConfig = config
        status = .connecting("Connecting to \(config.sshHost)…")

        let client: ASRClient
        do {
            let (startedClient, health) = try await session.start { [weak self] message in
                Task { @MainActor in
                    guard let self, case .connecting = self.status else { return }
                    self.status = .connecting(message)
                }
            }
            client = startedClient
            self.client = startedClient
            heldClient = nil
            serverCanPrefetch = health.prefetch ?? false
            serverLabel = ["GPU", health.asr, health.ollamaModel].compactMap { $0 }.joined(separator: " · ")
        } catch {
            // Stop pressed mid-connect: the cancelled requests fail like any
            // network error, but that is not a failure worth reporting.
            guard !Task.isCancelled else { return }
            fail(error.localizedDescription)
            return
        }
        guard !Task.isCancelled else { return }

        // A fresh segmenter numbers its utterances from zero again.
        segmenter = UtteranceSegmenter()
        partialUtterance = -1
        settledUtterance = -1
        startFinalWorker(client: client)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Live captioning"
        )
        status = .listening(serverLabel)
        if listensToMac { startListening(client: client) }
    }

    /// macOS gates every input device behind the microphone permission,
    /// BlackHole included.
    private static func mayHearInput() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    private static let inputAccessOff =
        "Audio input access is off. Enable LiveTrans in System Settings > Privacy & Security > Microphone."

    private func startListening(client: ASRClient) {
        guard listenTask == nil else { return }
        listenTask = Task { [weak self] in await self?.listen(client: client) }
    }

    private func listen(client: ASRClient) async {
        let source = makeSource()
        if source is InputDeviceSource, !(await Self.mayHearInput()) {
            fail(Self.inputAccessOff)
            return
        }
        guard !Task.isCancelled, listensToMac else { return }
        let frames: AsyncStream<Data>
        do {
            frames = try source.start()
            self.source = source
            if let captureUID = (source as? InputDeviceSource)?.captureDeviceUID,
               UserDefaults.standard.bool(forKey: AppSettings.autoRouteOutput) {
                outputRouter.engage(captureUID: captureUID)
            }
        } catch {
            fail("Could not start audio: \(error.localizedDescription)")
            return
        }
        vad = VoiceActivityDetector()
        for await frame in frames {
            process(frame, client: client)
        }
        // A file source simply runs out. An input device's stream only ends
        // when the device could not be reopened after a configuration change.
        if !Task.isCancelled, source is InputDeviceSource {
            fail("The audio input stopped. Check the input device in Settings, then press Start.")
        }
    }

    /// The Mac's audio let go, the server kept: the input closed and the
    /// sound output put back.
    private func stopListening() {
        listenTask?.cancel()
        listenTask = nil
        partialTask?.cancel()
        partialTask = nil
        source?.stop()
        source = nil
        outputRouter.restore()
        partialText = ""
        isSpeaking = false
        inputLevel = 0
    }

    private func fail(_ message: String) {
        stop()
        status = .failed(message)
    }

    private func makeSource() -> AudioSource {
        #if DEBUG
        if let path = UserDefaults.standard.string(forKey: AppSettings.demoAudioPath), !path.isEmpty {
            return FileSource(url: URL(fileURLWithPath: path))
        }
        #endif
        // No match (BlackHole not installed, say) falls back to the default
        // input.
        let name = UserDefaults.standard.string(forKey: AppSettings.inputDeviceName) ?? ""
        return InputDeviceSource(device: AudioInputDevice.matching(name))
    }

    private func process(_ frame: Data, client: ASRClient) {
        let isSpeech = vad.isSpeech(frame, inUtterance: segmenter.isActive)
        frameCount += 1
        if frameCount % 3 == 0 {
            // ~10 Hz is plenty for a level meter, and for picking up a
            // sensitivity change made in Settings while captioning.
            vad.speechRatio = AppSettings.speechRatio
            inputLevel = vad.lastRMS
            // The bar a frame has to clear right now, so the mark steps down
            // while an utterance is open.
            speechThreshold = segmenter.isActive ? vad.continuationThreshold : vad.threshold
        }

        for event in segmenter.process(frame: frame, isSpeech: isSpeech) {
            switch event {
            case .started(let utterance):
                isSpeaking = true
                if let videoClock {
                    let now = Date()
                    utteranceMoments[utterance] = Task {
                        let moment = await videoClock(now)
                        if let moment { self.resolvedMoments[utterance] = moment }
                        return moment
                    }
                }
            case .partial(let audio, let utterance):
                requestPartial(audio, utterance: utterance, client: client)
            case .final(let audio, let utterance):
                isSpeaking = false
                let seconds = Double(audio.count / AudioFormat.frameBytes) * AudioFormat.frameDuration
                print(String(
                    format: "utterance %d: %.1f s, noise floor %.0f, threshold %.0f",
                    utterance, seconds, vad.noiseFloor ?? 0, vad.threshold
                ))
                awaited += 1
                finals?.yield((id: utterance, audio: audio))
            case .discarded(let utterance):
                isSpeaking = false
                print("utterance \(utterance) discarded: too brief to be speech")
                utteranceMoments[utterance] = nil
                resolvedMoments[utterance] = nil
                settle(utterance)
            }
        }
    }

    /// At most one partial in flight. They are only a preview, so when the
    /// server is slower than the partial interval the stale one is skipped
    /// rather than queued behind.
    private func requestPartial(_ audio: Data, utterance: Int, client: ASRClient) {
        guard partialTask == nil else { return }
        // A preview of something already captioned would only show under
        // the captions what is about to replace one of them.
        if let moment = resolvedMoments[utterance],
           isPrefetched?(moment) == true || Self.isCaptioned(captions, from: moment, spoken: Self.seconds(of: audio)) {
            return
        }
        partialTask = Task {
            defer { partialTask = nil }
            guard
                let result = try? await client.transcribe(pcm: audio, beamSize: 1, translate: false),
                !Task.isCancelled, utterance > settledUtterance, !result.japanese.isEmpty
            else { return }
            partialUtterance = utterance
            partialText = result.japanese
        }
    }

    /// Finals go through one queue so captions appear in the order spoken,
    /// even when a short utterance would otherwise overtake a long one.
    private func startFinalWorker(client: ASRClient) {
        let (stream, continuation) = AsyncStream.makeStream(of: (id: Int, audio: Data).self)
        finals = continuation
        finalWorker = Task {
            for await final in stream {
                await transcribeFinal(final.audio, utterance: final.id, client: client)
                // Stopped meanwhile, the count is already back at none.
                awaited = max(awaited - 1, 0)
                settle(final.id)
            }
        }
    }

    private func transcribeFinal(_ audio: Data, utterance: Int, client: ASRClient) async {
        // The moment is when the first speech was noticed, after the pre-roll.
        let moment = await utteranceMoments.removeValue(forKey: utterance)?.value
        resolvedMoments[utterance] = nil
        let spoken = Self.seconds(of: audio) - segmenter.config.preRoll - segmenter.config.postRoll
        if let moment, isPrefetched?(moment) == true {
            // Its captions were fetched ahead from the video's own audio,
            // which beats a cut of what the speakers played.
            print(String(format: "utterance %d: pre-fetched captions cover it, dropped", utterance))
            return
        }
        // Heard from a stretch of the video that has captions already: the
        // sentence played again from a caption, or the video played on from
        // there, or taken back. Nobody is waiting on it, so it can be heard
        // with care, and what it gives corrects those captions.
        let heardAgain = moment.map { Self.isCaptioned(captions, from: $0, spoken: spoken) } ?? false
        let beamSize = heardAgain ? Self.replayBeamSize : Self.liveBeamSize
        let prompt = heardAgain ? contextPrompt(before: moment!, spoken: spoken) : nil
        for attempt in 1...Self.remoteRetries {
            do {
                let result = try await client.transcribe(
                    pcm: audio, beamSize: beamSize, translate: true, prompt: prompt
                )
                guard !Task.isCancelled else { return }
                status = .listening(serverLabel)
                if result.lines.allSatisfy(\.ja.isEmpty) {
                    print("utterance \(utterance): the server heard no words")
                }
                let lines = captionLines(result, from: moment, spoken: spoken)
                if heardAgain {
                    print(String(format: "utterance %d: %.1f s heard again", utterance, spoken))
                }
                captions = Self.merge(lines, into: captions, prompt: prompt ?? "")
                onCaptionsPlaced?()
                return
            } catch {
                guard !Task.isCancelled else { return }
                // A restart takes a couple of seconds, so waiting beats
                // dropping: the audio is already buffered and nothing is lost.
                status = .reconnecting
                await session?.ensureUp()
                if attempt < Self.remoteRetries {
                    try? await Task.sleep(nanoseconds: Self.remoteRetryDelay)
                } else {
                    print("utterance \(utterance) dropped after \(attempt) attempts: \(error.localizedDescription)")
                }
            }
        }
    }

    private func captionLines(_ result: Transcription, from moment: VideoMoment?, spoken: TimeInterval) -> [Caption] {
        let lines = result.lines.filter { !$0.ja.isEmpty }
        let moments = Self.moments(of: lines, from: moment, spoken: spoken, preRoll: segmenter.config.preRoll)
        return zip(lines, moments).map { line, moment in
            print("\(line.ja)\n-> \(line.en)")
            return makeCaption(japanese: line.ja, english: line.en, moment: moment)
        }
    }

    nonisolated static func seconds(of audio: Data) -> TimeInterval {
        Double(audio.count / AudioFormat.frameBytes) * AudioFormat.frameDuration
    }

    /// How much of the video, in seconds, `a` and `b` both cover: zero when
    /// they don't, or are not on the same page.
    nonisolated static func overlap(_ a: VideoMoment, _ b: VideoMoment) -> TimeInterval {
        guard a.tabID == b.tabID, a.url == b.url, let aEnd = a.end, let bEnd = b.end else { return 0 }
        return max(min(aEnd, bEnd) - max(a.seconds, b.seconds), 0)
    }

    /// Whether `spoken` seconds heard from `moment` are of a stretch of the
    /// video that has captions.
    nonisolated static func isCaptioned(_ captions: [Caption], from moment: VideoMoment, spoken: TimeInterval) -> Bool {
        let span = moment.advanced(by: max(spoken, 0)).seconds
        var heard = moment
        heard.end = span
        return captions.contains { caption in
            caption.moment.map { overlap(heard, $0) > 0 } ?? false
        }
    }

    /// `lines` heard from the video put among `captions`. A line heard over
    /// a stretch the captions cover is one of them heard again, and the
    /// captions it was heard over are judged one by one: a caption is
    /// replaced when the lines account for it, by covering at least
    /// `rehearingMinimumCover` of its stretch and keeping
    /// `replayMinimumResemblance` of its characters, or by a line of its
    /// own, mostly inside it, over `rehearingFullCover` of it, which is
    /// believed whatever it says: a caption that was wrong is put right by
    /// nothing that resembles it. A caption the lines cover only in part,
    /// or whose words a line fused with its neighbour's lost, is kept: a
    /// re-hearing may mend a caption, never lose one. Lines that are only
    /// the context the model was handed are its echo over sound that
    /// isn't speech, and change nothing. A line mostly over captions it
    /// did not replace is a fragment of them, and dropped. Any other line
    /// is new, and goes in the order of the video. The lines replacing
    /// captions have ids of their own: an analysis of the old text must not
    /// pass for one of the new.
    nonisolated static func merge(_ lines: [Caption], into captions: [Caption], prompt: String) -> [Caption] {
        // Lines and captions that overlap in the video, grouped: a sentence
        // can come back as two lines, and two as one.
        var parent = Array(0..<(lines.count + captions.count))
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { i = parent[i] }
            return i
        }
        var overlaps: [Int: TimeInterval] = [:]
        for (li, line) in lines.enumerated() {
            guard let heard = line.moment else { continue }
            for (ci, caption) in captions.enumerated() {
                guard let old = caption.moment else { continue }
                let shared = overlap(heard, old)
                guard shared > 0 else { continue }
                overlaps[li, default: 0] += shared
                parent[root(lines.count + ci)] = root(li)
            }
        }
        var groups: [Int: (lines: [Int], captions: [Int])] = [:]
        for li in lines.indices { groups[root(li), default: ([], [])].lines.append(li) }
        for ci in captions.indices { groups[root(lines.count + ci), default: ([], [])].captions.append(ci) }

        let length = { (caption: Caption) -> TimeInterval in
            max((caption.moment?.end ?? 0) - (caption.moment?.seconds ?? 0), 0.001)
        }
        var replacing: [Int: [Caption]] = [:]  // first caption index -> its group's lines
        var removed = Set<Int>()
        var new: [Caption] = []
        // In the order the lines came in: a dictionary gives its groups back
        // in any order, and two sentences of one utterance would swap.
        for group in groups.values.filter({ !$0.lines.isEmpty }).sorted(by: { $0.lines[0] < $1.lines[0] }) {
            let heard = group.lines.map { lines[$0] }
            let text = heard.map(\.japanese).joined()
            guard !group.captions.isEmpty else {
                new.append(contentsOf: heard)
                continue
            }
            if isEcho(text, of: prompt) {
                print("heard again as its context, kept: \(group.captions.map { captions[$0].japanese }.joined())")
                continue
            }
            var taken: [Int] = []
            for ci in group.captions {
                let caption = captions[ci]
                guard let old = caption.moment else { continue }
                var cover = 0.0, own = 0.0
                for line in heard {
                    guard let moment = line.moment else { continue }
                    let shared = overlap(moment, old)
                    cover += shared
                    if shared >= length(line) / 2 { own += shared }
                }
                cover /= length(caption)
                own /= length(caption)
                if own >= rehearingFullCover
                    || cover >= rehearingMinimumCover && resemblance(of: text, to: caption.japanese) >= replayMinimumResemblance {
                    taken.append(ci)
                } else if cover >= rehearingMinimumCover {
                    print("heard again as something else, kept: \(caption.japanese) (heard: \(text))")
                } else if cover > 0 {
                    print("heard again only in part, kept: \(caption.japanese) (heard: \(text))")
                }
            }
            // A line belongs to the captions it replaced when it lies over
            // them more than over the ones kept; one over a kept caption is
            // a fragment of it, or it heard again, and dropped.
            var replacement: [Caption] = []
            for li in group.lines {
                let line = lines[li]
                guard let moment = line.moment else { continue }
                let overTaken = taken.reduce(0.0) { $0 + overlap(moment, captions[$1].moment!) }
                let overAll = overlaps[li] ?? 0
                if !taken.isEmpty, overTaken >= overAll / 2 {
                    replacement.append(line)
                } else if overAll >= length(line) * rehearingMinimumCover {
                    print("a fragment of a caption, dropped: \(line.japanese)")
                } else {
                    new.append(line)
                }
            }
            if let first = taken.min(), !replacement.isEmpty {
                print("heard again: \(taken.map { captions[$0].japanese }.joined()) -> \(replacement.map(\.japanese).joined())")
                replacing[first] = replacement
                removed.formUnion(taken)
            }
        }

        var result: [Caption] = []
        for (ci, caption) in captions.enumerated() {
            if let lines = replacing[ci] { result.append(contentsOf: lines) }
            if !removed.contains(ci) { result.append(caption) }
        }
        // New lines go before the first caption of the same page that starts
        // after they do, else at the end: a sentence missed live and heard
        // on the way back lands where it was said, and a live one is last.
        // By where they start, not end: a sentence runs up to the next one,
        // or a little into it, and would otherwise land after it.
        for line in new {
            let at = line.moment.flatMap { heard in
                result.firstIndex { caption in
                    guard let old = caption.moment, old.tabID == heard.tabID, old.url == heard.url else { return false }
                    return old.seconds > heard.seconds
                }
            }
            result.insert(line, at: at ?? result.count)
        }
        return result
    }

    /// Whether `heard` is only the context the model was given, which it
    /// gives back over sound that isn't speech.
    nonisolated static func isEcho(_ heard: String, of prompt: String) -> Bool {
        let heard = content(of: heard)
        return !heard.isEmpty && content(of: prompt).contains(heard)
    }

    /// The share of `original`'s characters that `heard` keeps, in order.
    nonisolated static func resemblance(of heard: String, to original: String) -> Double {
        let a = Array(content(of: original)), b = Array(content(of: heard))
        guard !a.isEmpty else { return 1 }
        // Longest common subsequence, one row at a time.
        var previous = [Int](repeating: 0, count: b.count + 1)
        for x in a {
            var current = [Int](repeating: 0, count: b.count + 1)
            for (j, y) in b.enumerated() {
                current[j + 1] = x == y ? previous[j] + 1 : max(previous[j + 1], current[j])
            }
            previous = current
        }
        return Double(previous[b.count]) / Double(a.count)
    }

    /// The text without the punctuation and spaces that vary between two
    /// hearings of the same words.
    private nonisolated static func content(of text: String) -> String {
        text.filter { !$0.isWhitespace && !$0.isPunctuation && !$0.isSymbol }
    }

    /// The captions before the stretch about to be heard again, for the
    /// transcription to hear it in context.
    private func contextPrompt(before moment: VideoMoment, spoken: TimeInterval) -> String {
        var heard = moment
        heard.end = moment.advanced(by: max(spoken, 0)).seconds
        let index = captions.firstIndex { caption in
            caption.moment.map { Self.overlap(heard, $0) > 0 } ?? false
        } ?? captions.count
        return captions[max(index - Self.replayContextCaptions, 0)..<index].map(\.japanese).joined()
    }

    /// Where each sentence of an utterance starts and ends. `start` is when
    /// the first speech was heard, and the audio sent began `preRoll`
    /// earlier, so a sentence the server placed in that audio is placed
    /// from there. One it could not place is put by its share of the text,
    /// which is close enough to land on the right sentence.
    nonisolated static func moments(
        of lines: [CaptionPair], from start: VideoMoment?, spoken: TimeInterval, preRoll: TimeInterval = 0
    ) -> [VideoMoment?] {
        guard let start else { return lines.map { _ in nil } }
        let total = Double(max(lines.reduce(0) { $0 + $1.ja.count }, 1))
        var before = 0
        return lines.map { line in
            var moment: VideoMoment
            if let from = line.start, let to = line.end, to > from {
                moment = start.advanced(by: max(from - preRoll, 0))
                moment.end = start.advanced(by: max(to - preRoll, 0)).seconds
            } else {
                moment = start.advanced(by: max(spoken, 0) * Double(before) / total)
                moment.end = start.advanced(by: max(spoken, 0) * Double(before + line.ja.count) / total).seconds
            }
            before += line.ja.count
            return moment
        }
    }

    private func settle(_ utterance: Int) {
        settledUtterance = max(settledUtterance, utterance)
        if partialUtterance <= settledUtterance {
            partialText = ""
        }
    }
}
