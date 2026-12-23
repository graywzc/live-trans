import Foundation
import Observation

/// The dev mode of captioning ahead: one step of the pipeline run on its
/// own, through the GPU host, over the whole of a Chrome video's audio,
/// for looking at what the step does. The host fetches the video from its
/// start and runs the step over everything it has, again as more arrives;
/// what it finds goes on a timeline in the Dev panel, where a stretch
/// can be picked out and heard from the fetched audio. No captions are
/// made, and the live listener goes on as it is.
@MainActor
@Observable
final class DevPipeline {
    /// The steps that can be run, in the pipeline's order.
    enum Step: String, CaseIterable, Identifiable {
        /// Silero finding where the speech is.
        case speech
        /// The same, with FireRedVAD in Silero's place.
        case speechFireRed = "speech-firered"
        /// The same, with FireRedVAD and pyannote's segmentation model
        /// averaged.
        case speechMean = "speech-mean"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .speech: "1 · Speech (Silero)"
            case .speechFireRed: "1 · Speech (FireRedVAD)"
            case .speechMean: "1 · Speech (FireRedVAD + pyannote)"
            }
        }

        /// What finds the speech in the step.
        var finder: String {
            switch self {
            case .speech: "Silero"
            case .speechFireRed: "FireRedVAD"
            case .speechMean: "FireRedVAD and pyannote together"
            }
        }
    }

    struct Job: Equatable {
        let id: String
        var tabID: Int
        let page: String
        let step: Step
        var duration: Double?
        /// Whether the host keeps what it makes of the video (Default), or
        /// nothing anywhere (Incognito).
        var keeps = true
        /// How far the audio has come, from the video's start.
        var fetched = 0.0
        /// Up to where k2's captions are made from the video's start.
        var ready = 0.0
        /// The stretches they are made over, from the start and from each
        /// place the video was played ahead of them.
        var stretches: [CaptionStretch] = []
        /// Up to where the step has looked.
        var analysed = 0.0
        /// Up to where the words have been heard; whether re-timed.
        var worded = 0.0
        var aligned = false
        /// Whether the speakers have been told apart over the whole video;
        /// up to where they are so far, and the stretch being told now.
        var spoken = false
        var spokenTo = 0.0
        var telling: ClosedRange<Double>?
        /// Up to where the captions are cut where the speaker changes, when
        /// the host says, and the section being cut now.
        var cut: Double?
        var cutting: ClosedRange<Double>?
        /// How many texts the other recognizers have given.
        var others = 0
        var state = "running"
        /// Whether the host was told to hold the step.
        var paused = false
        /// The audio came from the host's cache rather than a fetch.
        var cached = false
        /// How many of the job's captions are on the list, and what the
        /// host says of the captions ("running", "done", "failed: ...").
        var seenLines = 0
        var captions = "running"
        /// What the host holds of the video for the phone ("none",
        /// "running", "done", "failed: ..."), and seconds of it so far.
        var bundle = "none"
        var bundleFetched = 0.0
        /// Where the phone fetches the host's bundles, once the host serves
        /// them, or why it could not.
        var bundleURL: String?
        var bundleServeError: String?
        /// What the host is busy with for it right now.
        var running: [String] = []
        /// Whether the other recognizers are done, translated too, which
        /// the host waits for before keeping the video.
        var othersReady = true
    }

    /// What FireRedVAD's event model hears besides speech, drawn over the
    /// stretches of speech to tell a song or a score from talk.
    struct SoundEvents: Equatable {
        var singing: [ClosedRange<Double>] = []
        /// Music with neither singing nor speech in it.
        var music: [ClosedRange<Double>] = []

        var isEmpty: Bool { singing.isEmpty && music.isEmpty }
    }

    /// A video gone over from, as it was left: its job held on the host, and
    /// all that was shown of it, for going back to it. In memory only.
    struct ParkedRun {
        /// Nil once the host has let the job go; what it made still shows.
        var job: Job?
        var keeps = true
        var captions: [Caption] = []
        var speech: [ClosedRange<Double>] = []
        var events = SoundEvents()
        var reference: [ReferenceLine] = []
        var referencePage: String?
        var words: [HeardWord] = []
        var speakers: [SpeakerTurn] = []
        var others: [OtherHearing] = []
        var picks: [Int: Pick] = [:]
        var pickBook: PickBook?
        var problem: String?
        var selection: ClosedRange<Double>?
        var cursor: Double?

        /// The same run for the page open in the tab `id`.
        func inTab(_ id: Int) -> ParkedRun {
            var run = self
            run.job?.tabID = id
            run.captions = captions.map { caption in
                guard let moment = caption.moment, moment.tabID != id else { return caption }
                var caption = caption
                caption.moment = VideoMoment(
                    tabID: id, url: moment.url, seconds: moment.seconds, end: moment.end, rate: moment.rate,
                    playing: moment.playing, duration: moment.duration
                )
                return caption
            }
            return run
        }
    }

    static let probeInterval: TimeInterval = 3
    static let pollInterval: TimeInterval = 1

    private(set) var job: Job?
    /// Where the speech is, as the step found it.
    private(set) var speech: [ClosedRange<Double>] = []
    /// What else the step heard, when FireRedVAD is in it.
    private(set) var events = SoundEvents()
    /// The episode's official subtitles, when the host has them, to set
    /// beside the step's captions; and the page they are of.
    private(set) var reference: [ReferenceLine] = []
    private(set) var referencePage: String?
    @ObservationIgnored private var matched: (key: [Int], lines: [Int: [String]]) = ([], [:])
    /// The words nemo-v2 alone hears over the audio, to judge the step by.
    private(set) var words: [HeardWord] = []
    /// Who speaks when, as DiariZen tells the voices apart.
    private(set) var speakers: [SpeakerTurn] = []
    /// The captions heard again by the other recognizers.
    private(set) var others: [OtherHearing] = []
    /// Their texts with readings, by text, made once each.
    @ObservationIgnored private var otherRuby: [String: [RubyToken]] = [:]
    /// The recognizer picked per caption of this video, or the text typed
    /// in place of theirs, by where it starts, and what keeps them with the
    /// host (Default); in Incognito in memory only, let go with the
    /// captions. None in the Mac's memory after the video.
    private(set) var picks: [Int: Pick] = [:]
    @ObservationIgnored private var pickBook: PickBook?
    /// Typed texts with readings, by text, made once each.
    @ObservationIgnored private var typedRuby: [String: [RubyToken]] = [:]
    /// Off at launch, until Start or Load.
    private(set) var isPaused = true
    /// Why the host could not fetch or run over the video, as
    /// `Prefetcher.problem`; kept until a job starts, as such a video is
    /// not tried again.
    private(set) var problem: String?
    /// The videos the host keeps captions of, as it last listed them.
    private(set) var processed: [ProcessedVideo] = []
    /// The one of them chosen under the captions, which Load opens in
    /// Chrome; nil for a Chrome tab.
    private(set) var picked: ProcessedVideo?
    /// The videos gone over from, by page.
    private(set) var parked: [String: ParkedRun] = [:]
    /// The page of the video shown, once one was started or chosen.
    private(set) var shownPage: String?
    /// Counts the times another video was gone over to: what was asked of
    /// the host or of Chrome before the last is of another video.
    private(set) var switches = 0
    @ObservationIgnored private var switchedAt = Date.distantPast
    /// The switch paused the video shown, so Start or Resume plays it on.
    @ObservationIgnored private var playsOnStart = false
    /// "Find the video" was chosen: the one it finds is gone over to as one
    /// chosen by name is.
    @ObservationIgnored private var isFinding = false
    /// Told when another video is shown, with the page left and the new one.
    @ObservationIgnored var onSwitch: (@MainActor (_ from: String, _ to: String) -> Void)?
    /// Told the pages still to be had, for what is kept of others to go.
    @ObservationIgnored var onPagesOpen: (@MainActor (Set<String>) -> Void)?
    /// The stretch of the video picked out on the timeline.
    var selection: ClosedRange<Double>?
    /// Where the pointer was put on the timeline by a click, for playing
    /// from there.
    private(set) var cursor: Double?
    /// The pointer has been put somewhere since Space was last pressed, so
    /// the next press plays from there rather than pausing or resuming;
    /// until then the pointer stays where it was put, and after it goes
    /// with the video.
    private(set) var cursorArmed = false
    /// Where Space last sent the video, and when: until the video says it
    /// is there, the pointer stays put rather than going back to where the
    /// video was.
    private(set) var playedFrom: (seconds: Double, at: Date)?
    let player = ClipPlayer()

    /// The step run, kept across launches. Choosing another while a job
    /// runs stops that job, and the chosen step starts over the same video,
    /// from the audio the host kept of it.
    var step = Step(rawValue: UserDefaults.standard.string(forKey: AppSettings.pipelineStep) ?? "") ?? .speechMean {
        didSet {
            guard step != oldValue else { return }
            UserDefaults.standard.set(step.rawValue, forKey: AppSettings.pipelineStep)
            lastProbe = .distantPast
            Task { await tick() }
        }
    }

    var isActive: Bool { job != nil }

    private let engine: CaptionEngine
    private let video: ChromeVideo
    private var loop: Task<Void, Never>?
    private var isTicking = false
    private var lastProbe = Date.distantPast
    private var lastPlayReport = Date.distantPast
    /// Pages the host could not fetch or run a step over, with the step:
    /// not tried again with that step until the app is relaunched. Another
    /// step may still work there (FireRedVAD fails where its files are
    /// missing, Silero does not).
    private var failedPages: Set<String> = []

    private static func failure(_ page: String, _ step: Step) -> String { "\(step.rawValue) \(page)" }

    /// The page whose pre-roll ad was last skipped, so it is told once.
    private var skippedAdPage: String?

    /// Whether what the pipeline makes is kept: Default's, on the host, for
    /// Load, the phone and the picks; Incognito keeps nothing anywhere and
    /// is otherwise the same. See `SidePanel.isDev`.
    var keeps: @MainActor () -> Bool = { true }

    init(engine: CaptionEngine, video: ChromeVideo) {
        self.engine = engine
        self.video = video
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
            }
        }
    }

    /// Asks the host what it has processed.
    func refreshProcessed() async {
        guard let listed = await ProcessedVideo.list(host: AppSettings.serverConfig.sshHost) else { return }
        processed = listed
    }

    /// Whether the host keeps captions of the video at `page`.
    func isProcessed(_ page: String?) -> Bool {
        processed.contains { $0.page == page }
    }

    /// Nothing is offered once out of Default.
    func forgetProcessed() {
        processed = []
        if picked != nil {
            picked = nil
            shownPage = nil
        }
    }

    // MARK: Going over to another video

    /// Whether the host holds a job, of the video shown or of one gone over
    /// from: Incognito's Stop keeps the host for them.
    var hasJobs: Bool { job != nil || parked.values.contains { $0.job != nil } }

    /// Whether the video at `page` was started and then gone over from.
    func isParked(_ page: String) -> Bool { parked[page]?.job != nil }

    /// A tab chosen under the captions. Going over to it from another
    /// video pauses both in Chrome and holds the host's work on the one
    /// left. The host goes on at once with the new one if it was started
    /// before; if not, nothing begins until Start.
    func choose(_ tab: ChromeScript.Tab) {
        isFinding = false
        let old = video.controlled?.id ?? job?.tabID
        guard picked != nil || (old != nil && old != tab.id) else {
            video.pin(tab)
            return
        }
        show(page: tab.url, tabID: tab.id)
        video.switchTo(tab, from: old)
        // Going on already, there is no Start to play it.
        playsOnStart = isPaused
    }

    /// A processed video chosen: the same, with nothing in Chrome to show
    /// until Load opens it.
    func choose(_ processed: ProcessedVideo) {
        guard picked?.id != processed.id else { return }
        isFinding = false
        let old = picked == nil ? video.controlled?.id ?? job?.tabID : nil
        show(page: processed.page, tabID: nil)
        picked = processed
        if let old { video.pause(old) }
    }

    /// "Find the video" chosen: the tab is looked for again.
    func findVideo() {
        if picked != nil {
            // Back from a processed video never opened.
            show(page: video.controlled.map(page(of:)) ?? "", tabID: video.controlled?.id)
        }
        isFinding = job != nil
        video.pin(nil)
    }

    private func page(of tab: ChromeScript.Tab) -> String {
        if !tab.url.isEmpty { return tab.url }
        return video.tabs.first { $0.id == tab.id }?.url ?? "tab \(tab.id)"
    }

    /// Puts away what is shown, held, and shows the video at `page`: as it
    /// was left, its job going on, if it was started before and is open in
    /// the tab `tabID`; else blank, waiting for Start.
    private func show(page: String, tabID: Int?) {
        let old = shownPage ?? video.controlled.map(self.page(of:)) ?? ""
        player.stop()
        if job != nil || !engine.captions.isEmpty || problem != nil {
            var held = job
            held?.running = []
            parked[old] = ParkedRun(
                job: held, keeps: job?.keeps ?? keeps(), captions: engine.captions, speech: speech, events: events,
                reference: reference, referencePage: referencePage, words: words, speakers: speakers, others: others,
                picks: picks, pickBook: pickBook, problem: problem, selection: selection, cursor: cursor
            )
        }
        var run = ParkedRun()
        if let kept = parked[page], kept.keeps == keeps() {
            parked[page] = nil
            run = tabID.map(kept.inTab) ?? kept
        }
        switches += 1
        switchedAt = Date()
        // After Stop nothing goes on by itself, nor before Load has opened
        // a processed video.
        isPaused = run.job == nil || tabID == nil || !engine.isRunning
        playsOnStart = false
        picked = nil
        shownPage = page
        job = run.job
        speech = run.speech
        events = run.events
        reference = run.reference
        referencePage = run.referencePage
        words = run.words
        speakers = run.speakers
        others = run.others
        picks = run.picks
        pickBook = run.pickBook
        problem = run.problem
        selection = run.selection
        cursor = run.cursor
        cursorArmed = false
        playedFrom = nil
        engine.show(run.captions)
        // The step it was run with, or it would be run again with another.
        if let ran = run.job?.step { step = ran }
        lastProbe = .distantPast
        onSwitch?(old, page)
        refreshPicks()
        Task { await tick() }
    }

    /// Changes the job `id`, whether it is of the video shown or, gone over
    /// from meanwhile, among those parked.
    private func change(_ id: String, _ change: (inout Job) -> Void) {
        if job?.id == id {
            change(&job!)
        } else if let page = parked.first(where: { $0.value.job?.id == id })?.key {
            change(&parked[page]!.job!)
        }
    }

    /// Has the host hold the jobs gone over from, those not told so yet.
    private func holdParked(client: ASRClient) async {
        for held in parked.values.compactMap(\.job) where !held.paused {
            do {
                try await client.setPrefetch(job: held.id, paused: true)
                // Gone back to and let go on meanwhile, tick says so next.
                change(held.id) { $0.paused = true }
            } catch let error as ASRClient.ClientError where error.isNoSuchJob {
                forgetJob(held.id)
            } catch {
                print("step pause: \(error.localizedDescription)")
            }
        }
    }

    /// The host has no such job any more: what it made still shows, and
    /// Start makes the video's captions again.
    private func forgetJob(_ id: String) {
        if job?.id == id {
            job = nil
            isPaused = true
            ActivityLog.tell("The host let this video go: Start makes its captions again")
        } else if let page = parked.first(where: { $0.value.job?.id == id })?.key {
            parked[page]?.job = nil
        }
    }

    /// Lets go the videos gone over from that can't be gone back to: made
    /// in the other mode, or, as Chrome's tabs were last listed since the
    /// switch, open in none.
    private func pruneParked() async {
        var gone = parked.filter { $0.value.keeps != keeps() }.map(\.key)
        if video.tabsAt > switchedAt {
            let open = Set(video.tabs.map(\.url)).union(processed.map(\.page))
            gone += parked.keys.filter { !open.contains($0) && !gone.contains($0) }
            onPagesOpen?(open)
        }
        guard !gone.isEmpty else { return }
        let jobs = gone.compactMap { parked.removeValue(forKey: $0)?.job?.id }
        for id in jobs { await (engine.client ?? engine.heldClient)?.stopPrefetch(job: id) }
        letGoIdleHost()
    }

    /// A host kept by Stop only for jobs that are gone now goes too.
    private func letGoIdleHost() {
        if !engine.isRunning, engine.isHoldingHost, !hasJobs { engine.stop() }
    }

    /// Dev mode's Start and Load: runs the step over the video, which takes
    /// from the host's cache whatever it made before over the video, and
    /// makes only what is missing.
    func load() {
        isPaused = false
        if playsOnStart {
            playsOnStart = false
            video.play()
        }
        lastProbe = .distantPast
        Task { await tick() }
    }

    /// Pause: the host holds the step where it is, the GPU idle, and goes
    /// on fetching the audio; the session, its loaded models and the
    /// captions stay, for Resume (`load`) to go on at once.
    func pause() {
        isPaused = true
        Task { await tick() }
    }

    /// Holds the step, as when captioning stops.
    func hold() {
        isPaused = true
    }

    /// Dev mode's Re-run: has the host forget what it kept of the job's
    /// video, then makes all of it again from a fresh fetch. Before a run,
    /// only forgets what it kept of the video at `page`, for Start to make
    /// it all again.
    func rerun(page: String?) {
        guard engine.isRunning, let client = engine.client, let current = job else {
            guard let page else { return }
            Task {
                guard let count = await KeptVideos.forget(config: AppSettings.serverConfig, page: page) else {
                    ActivityLog.tell("Could not forget this video's cache: the host did not answer over ssh")
                    return
                }
                await refreshProcessed()
                ActivityLog.tell(count == 0 ? "The host kept nothing of this video" : "Forgot this video's cache: Start makes all of it again")
            }
            return
        }
        Task {
            do {
                _ = try await client.clearDevCache(page: current.page)
            } catch {
                ActivityLog.tell("Could not forget this video's cache: \(error.localizedDescription)")
                return
            }
            // Another video was gone over to meanwhile: not that one's.
            guard job?.id == current.id else { return }
            await stopJob()
            guard job == nil, shownPage == nil || shownPage == current.page else { return }
            engine.clear()
            speech = []
            events = SoundEvents()
            words = []
            speakers = []
            others = []
            forgetPicks()
            selection = nil
            ActivityLog.tell("Forgot this video's cache: making all of it again")
            isPaused = false
            lastProbe = .distantPast
            await tick()
        }
    }

    /// The audio the job holds, when the video at `playhead` is its own.
    func fetched(on playhead: VideoMoment?) -> ClosedRange<Double>? {
        guard let job, let playhead, playhead.tabID == job.tabID, playhead.url == job.page, job.fetched > 0 else {
            return nil
        }
        return 0...job.fetched
    }

    /// How far each recognizer has captioned the video at `playhead`, when
    /// it is the job's: k2's, then the others', as `reached(...)` tells it.
    func reached(on playhead: VideoMoment?) -> [(label: String, seconds: Double)] {
        guard let job, isOnJob(playhead) else { return [] }
        let end = Self.firstEnd(of: job)
        return Self.reached(
            captions: job.captions, ready: job.ready, total: Self.total(of: job),
            own: ownCaptions(of: job).filter { $0.range.lowerBound < end }, others: others.filter { $0.start < end }
        )
    }

    /// How far each recognizer's text has been translated in the video at
    /// `playhead`, when it is the job's, as `translated(...)` tells it.
    func translated(on playhead: VideoMoment?) -> [(label: String, seconds: Double)] {
        guard let job, isOnJob(playhead) else { return [] }
        let end = Self.firstEnd(of: job)
        return Self.translated(
            captions: job.captions, total: Self.total(of: job), own: ownCaptions(of: job).filter { $0.range.lowerBound < end },
            others: others.filter { $0.start < end }
        )
    }

    /// Where telling the speakers apart is in the video at `playhead`, when
    /// it is the job's.
    func speakerState(on playhead: VideoMoment?) -> SpeakerState? {
        guard let job, isOnJob(playhead) else { return nil }
        return SpeakerState(told: job.spokenTo, telling: job.telling, done: job.spoken)
    }

    /// The host tells the speakers apart over the audio as it comes, a
    /// section at a time, or all the rest at once once it is all in.
    struct SpeakerState: Equatable {
        /// Up to where in the video they are told apart, from its start.
        var told = 0.0
        /// The stretch being told now.
        var telling: ClosedRange<Double>?
        /// Told over the whole video.
        var done = false
    }

    /// One of the host's tasks, a bar of its own in Activity: named as the
    /// running list names it, how far from the video's start it has come,
    /// and the stretch it is working on, when it says.
    struct Progress: Equatable {
        let task: String
        var reached: Double
        var underWay: ClosedRange<Double>?
        /// How far it has come in each stretch the video was played ahead
        /// into, from its start.
        var ahead: [ClosedRange<Double>] = []        /// The captions it left out behind where it has come, which
        /// nothing later fills: dark on its bar, and it is not done.
        var holes: [ClosedRange<Double>] = []
    }

    /// The tasks on the video at `playhead`, when it is the job's, in the
    /// order each works through it, and the length they are drawn against.
    func progress(on playhead: VideoMoment?) -> (total: Double, tasks: [Progress])? {
        guard let job, let speakers = speakerState(on: playhead) else { return nil }
        let total = Self.total(of: job)
        let tasks = Self.progress(
            fetched: job.fetched, total: total, reached: reached(on: playhead), translated: translated(on: playhead),
            speakers: speakers, cut: job.cut, cutting: job.cutting, analysed: job.analysed
        )
        let end = Self.firstEnd(of: job)
        let holes = Self.holes(own: ownCaptions(of: job).filter { $0.range.lowerBound < end }, others: others.filter { $0.start < end })
        return (total, Self.adding(ahead: Self.ahead(
            stretches: job.stretches, total: total, own: ownCaptions(of: job), others: others
        ), to: tasks).map { task in
            var task = task
            task.holes = holes[task.task] ?? []
            return task
        })
    }

    /// Where the captions made from the video's start end: where the first
    /// stretch the video was played ahead into begins.
    private static func firstEnd(of job: Job) -> Double {
        job.stretches.count > 1 ? job.stretches[0].end ?? .infinity : .infinity
    }

    /// How far each task has come in each stretch after the first, by its
    /// name: from the stretch's start, as `reached(...)`, `translated(...)`
    /// and the host tell it there.
    nonisolated static func ahead(
        stretches: [CaptionStretch], total: Double, own: [OwnCaption],
        others: [OtherHearing]
    ) -> [String: [ClosedRange<Double>]] {
        var ahead: [String: [ClosedRange<Double>]] = [:]
        for stretch in stretches.dropFirst() {
            let end = stretch.end ?? total
            let inside = own.filter { stretch.start <= $0.range.lowerBound && $0.range.lowerBound < end }
            let heard = others.filter { stretch.start <= $0.start && $0.start < end }
            func add(_ task: String, _ reach: Double) {
                let reach = min(reach, end)
                if reach > stretch.start { ahead[task, default: []].append(stretch.start...reach) }
            }
            for (label, seconds) in reached(captions: "running", ready: stretch.ready, total: end, own: inside, others: heard) {
                add("\(label) captioning", seconds)
            }
            for (label, seconds) in translated(captions: "running", total: end, own: inside, others: heard) {
                add("Translating \(label) captions", seconds)
            }
            add("Speaker detection", stretch.spoken)
            add("Cutting captions at speaker changes", stretch.cut)
        }
        return ahead
    }

    nonisolated static func adding(ahead: [String: [ClosedRange<Double>]], to tasks: [Progress]) -> [Progress] {
        tasks.map { task in
            var task = task
            task.ahead = ahead[task.task] ?? []
            return task
        }
    }

    /// The audio, the speech found in it from the start (when the host
    /// says), then k2's captions, the speakers told apart and the captions
    /// cut where they change (when the host says), the other recognizers
    /// hearing the cut captions, and each one's translations.
    nonisolated static func progress(
        fetched: Double, total: Double, reached: [(label: String, seconds: Double)],
        translated: [(label: String, seconds: Double)], speakers: SpeakerState, cut: Double?,
        cutting: ClosedRange<Double>? = nil, analysed: Double? = nil
    ) -> [Progress] {
        let heard = reached.map { Progress(task: "\($0.label) captioning", reached: $0.seconds) }
        var tasks = [Progress(task: "Audio download", reached: fetched)]
        if let analysed { tasks.append(Progress(task: "Speech detection", reached: min(analysed, fetched))) }
        tasks += heard.prefix(1)
        tasks.append(Progress(
            task: "Speaker detection", reached: speakers.done ? total : speakers.told,
            underWay: speakers.done ? nil : speakers.telling
        ))
        if let cut {
            // Striped over the section being cut, as far as it has not come.
            let underWay = cutting.flatMap { max($0.lowerBound, cut) < $0.upperBound ? max($0.lowerBound, cut)...$0.upperBound : nil }
            tasks.append(Progress(task: "Cutting captions at speaker changes", reached: cut, underWay: underWay))
        }
        tasks += heard.dropFirst()
        tasks += translated.map { Progress(task: "Translating \($0.label) captions", reached: $0.seconds) }
        return tasks
    }

    private static func total(of job: Job) -> Double {
        max(job.duration ?? 0, job.fetched)
    }

    /// The job's captions on the list: where each is, and whether it has
    /// its translation.
    private func ownCaptions(of job: Job) -> [OwnCaption] {
        engine.captions.compactMap { caption in
            guard let moment = caption.moment, moment.tabID == job.tabID, moment.url == job.page, let end = moment.end
            else { return nil }
            return OwnCaption(range: moment.seconds...max(end, moment.seconds), english: !caption.english.isEmpty,
                              heardBy: caption.heardBy, draft: caption.isDraft)
        }
    }

    /// A caption on the list, as the bars count it.
    struct OwnCaption: Equatable {
        var range: ClosedRange<Double>
        /// It has its translation.
        var english = true
        /// The recognizer whose text it is, when the host hears with
        /// three: then its line comes only once all three have heard it.
        var heardBy: String?
        /// k2's line ahead of the chosen one, which nemo and qwen are still hearing.
        var draft = false
    }

    /// Where a caption stands for one of the other recognizers.
    enum Covered { case yes, missed, waiting }

    /// Whether `name` has heard `caption` (or, `translating`, has its
    /// text of it translated): yes where its text is the caption's, where
    /// it heard the stretch (or heard nothing there, which leaves nothing
    /// to translate), and for any line of three heard as equals, which
    /// comes once all three have; missed where the host says it failed
    /// there; else still to come.
    nonisolated static func covered(
        _ caption: OwnCaption, by name: String, translating: Bool, entry: OtherHearing?
    ) -> Covered {
        guard !caption.draft else { return .waiting }
        if entry?.missed?.contains(name) == true { return .missed }
        let shown = OtherHearing.shown.first { $0.label == name }
        let text = shown.flatMap { entry?[keyPath: $0.text] }
        if caption.heardBy == name { return !translating || caption.english ? .yes : .waiting }
        if !translating { return caption.heardBy != nil || text != nil ? .yes : .waiting }
        // No entry beside a line of three heard as equals: none of the
        // others heard anything there (a host from before kept none).
        guard let entry, let shown else { return caption.heardBy != nil ? .yes : .waiting }
        if (text ?? "").isEmpty { return caption.heardBy != nil || text != nil ? .yes : .waiting }
        return entry[keyPath: shown.english] != nil ? .yes : .waiting
    }

    /// How far each recognizer has come from the video's start: k2 to
    /// where its captions are made, the whole video once they are done;
    /// each other one to the end of the furthest caption it has heard, the
    /// whole video once k2 is done and it has heard every caption. Each
    /// runs on over the silences between captions, which no one hears.
    nonisolated static func reached(
        captions: String, ready: Double, total: Double, own: [OwnCaption], others: [OtherHearing]
    ) -> [(label: String, seconds: Double)] {
        let done = captions == "done"
        let k2 = done ? max(total, ready) : max(ready, own.map(\.range.upperBound).max() ?? 0)
        return [("k2", k2)] + OtherHearing.shown.map { shown in
            let heard = coverage(of: own, by: shown.label, translating: false, others: others, done: done)
            return (shown.label, done && !heard.waiting ? k2 : min(heard.furthest, k2))
        }
    }

    /// How far `name` has come over the captions `own` (heard, or
    /// `translating`, translated; see `covered`): to the end of the
    /// furthest it has; those it missed, which nothing later fills; and
    /// whether any are still to come. k2's early lines left once the
    /// captions are done stand for nothing.
    nonisolated static func coverage(
        of own: [OwnCaption], by name: String, translating: Bool, others: [OtherHearing], done: Bool
    ) -> (furthest: Double, holes: [ClosedRange<Double>], waiting: Bool) {
        var furthest = 0.0, holes: [ClosedRange<Double>] = [], waiting = false
        for caption in own where !(done && caption.draft) {
            let entry = others.first { abs($0.start - caption.range.lowerBound) < 0.01 }
            switch covered(caption, by: name, translating: translating, entry: entry) {
            case .yes: furthest = max(furthest, caption.range.upperBound)
            case .missed: holes.append(caption.range)
            case .waiting: waiting = true
            }
        }
        return (furthest, holes, waiting)
    }

    /// The captions each other recognizer missed, and so has no
    /// translation of either, by the task's name: drawn on its bars as
    /// gaps, where they are, rather than as a bar never done.
    nonisolated static func holes(own: [OwnCaption], others: [OtherHearing]) -> [String: [ClosedRange<Double>]] {
        var holes: [String: [ClosedRange<Double>]] = [:]
        for shown in OtherHearing.shown {
            let heard = coverage(of: own, by: shown.label, translating: false, others: others, done: false).holes
            let translated = coverage(of: own, by: shown.label, translating: true, others: others, done: false).holes
            if !heard.isEmpty { holes["\(shown.label) captioning"] = heard }
            if !translated.isEmpty { holes["Translating \(shown.label) captions"] = translated }
        }
        return holes
    }

    /// How far each recognizer's text has been translated from the video's
    /// start: to the end of the furthest caption with its translation, the
    /// whole video once k2 is done and every caption has one. k2's text
    /// comes translated, but for one the translator gave up on; the others'
    /// are translated after they are heard.
    nonisolated static func translated(
        captions: String, total: Double, own: [OwnCaption], others: [OtherHearing]
    ) -> [(label: String, seconds: Double)] {
        let done = captions == "done"
        let k2 = done && own.allSatisfy(\.english) ? total : own.filter(\.english).map(\.range.upperBound).max() ?? 0
        return [("k2", k2)] + OtherHearing.shown.map { shown in
            let translated = coverage(of: own, by: shown.label, translating: true, others: others, done: done)
            return (shown.label, done && !translated.waiting ? total : translated.furthest)
        }
    }

    /// Whether the video at `playhead` is the one the job is of.
    func isOnJob(_ playhead: VideoMoment?) -> Bool {
        guard let job, let playhead else { return false }
        return playhead.tabID == job.tabID && playhead.url == job.page
    }

    /// Has the host forget every video and finding dev mode kept, over ssh
    /// so that no server need be up; how many there were, nil when the host
    /// could not be asked.
    func forgetCache() async -> Int? {
        let count = await KeptVideos.forget(config: AppSettings.serverConfig, page: nil)
        if count != nil { await refreshProcessed() }
        return count
    }

    /// Puts the pointer at `seconds` of the video, for Space to play from.
    func place(cursor seconds: Double) {
        cursor = max(seconds, 0)
        cursorArmed = true
    }

    /// Space: plays the Chrome video from the pointer when it has been put
    /// somewhere since the last press, and says so; otherwise nothing, and
    /// Space does what it always does. Without a video to play, the fetched
    /// audio is heard from there instead, for as much as the host gives.
    func playFromCursor() -> Bool {
        guard cursorArmed, let cursor, let job else { return false }
        cursorArmed = false
        let moment = VideoMoment(tabID: job.tabID, url: job.page, seconds: cursor)
        if video.send(.seek(moment, exact: true)) {
            playedFrom = (cursor, Date())
            ActivityLog.tell("Playing the video from \(Self.clock(cursor))")
        } else {
            hear(cursor...min(cursor + 120, job.fetched))
        }
        return true
    }

    /// Plays the selected stretch from the fetched audio, on the device
    /// being listened on, or stops it.
    func hearSelection() {
        if player.isPlaying {
            player.stop()
            return
        }
        guard let selection else { return }
        hear(selection)
    }

    private func hear(_ stretch: ClosedRange<Double>) {
        guard let job, let client = engine.client else { return }
        let from = max(stretch.lowerBound, 0), to = min(stretch.upperBound, max(job.fetched, from))
        guard to > from else { return }
        ActivityLog.tell("Hearing \(Self.clock(from))–\(Self.clock(to)) from the fetched audio")
        let player = player
        Task {
            do {
                let wav = try await client.prefetchAudio(job: job.id, from: from, to: to)
                try player.play(try WAVClip(data: wav), on: ClipPlayer.listeningDeviceUID())
            } catch {
                ActivityLog.tell("Could not hear \(Self.clock(from))–\(Self.clock(to)): \(error.localizedDescription)")
            }
        }
    }

    /// A job and its findings put in place without a host, for tests and
    /// previews.
    func show(
        job: Job, speech: [ClosedRange<Double>], events: SoundEvents = SoundEvents(), words: [HeardWord] = [],
        speakers: [SpeakerTurn] = []
    ) {
        self.job = job
        self.speech = speech
        self.events = events
        self.words = words
        self.speakers = speakers
    }

    /// How often the host is told where the video is while it plays
    /// where there are no captions, without having been moved there.
    static let playReportInterval: TimeInterval = 3

    /// The video is at `moment`: when no captions are made there yet, the
    /// host makes them on from there right away (or as soon as it has the
    /// audio, which it fetches as before), the speakers, the cuts and the
    /// other recognizers following a section at a time as from the start,
    /// and comes back for what they passed over after. Said at once when
    /// the video was `moved` there, by the bar, the timeline or in
    /// Chrome; otherwise every few seconds, so a video already far in
    /// when the job began, or one the captions fell behind, is followed
    /// too.
    func played(at moment: VideoMoment, moved: Bool = false) {
        guard let job, isOnJob(moment), job.captions == "running", !isPaused,
              Self.isAhead(of: job, at: moment.seconds), let client = engine.client else { return }
        guard moved || Date().timeIntervalSince(lastPlayReport) >= Self.playReportInterval else { return }
        lastPlayReport = Date()
        Task {
            do {
                guard try await client.jumpPrefetch(job: job.id, to: moment.seconds), self.job?.id == job.id else { return }
                ActivityLog.tell("Captions go on from \(Self.clock(moment.seconds)), where the video is played;"
                    + " what they passed over comes after")
            } catch {
                print("step jump: \(error.localizedDescription)")
            }
        }
    }

    /// Whether `seconds` of the job's video is past where the captions of
    /// the stretch it falls in are made: in audio the host has, or in
    /// audio still to come, which the host goes on from once it has it.
    nonisolated static func isAhead(of job: Job, at seconds: Double) -> Bool {
        guard seconds < job.fetched - 1 || job.state == "running" && seconds < (job.duration ?? .infinity) else {
            return false
        }
        let stretch = job.stretches.last { $0.start <= seconds }
        return seconds > (stretch?.ready ?? job.ready)
    }

    /// Plays the selected stretch in the Chrome video, which pauses at its
    /// end: the stretch itself, with no lead or tail.
    func playSelectionInChrome() {
        guard let selection, let job else { return }
        var moment = VideoMoment(tabID: job.tabID, url: job.page, seconds: selection.lowerBound)
        moment.end = selection.upperBound
        guard video.send(.seek(moment, exact: true)) else { return }
        ActivityLog.tell("Playing \(Self.clock(selection.lowerBound))–\(Self.clock(selection.upperBound)) in Chrome")
    }

    private func tick() async {
        guard !isTicking else { return }
        isTicking = true
        defer { isTicking = false }
        await pruneParked()
        guard engine.isRunning, engine.serverCanPrefetch, let client = engine.client else {
            // Incognito's Stop keeps the host, the job held there in memory
            // for Start to go on with, as Default's goes on from what the
            // host kept.
            if let held = engine.heldClient, job?.keeps != true {
                await holdParked(client: held)
                await holdJob(client: held)
            } else {
                // The host goes, and every job on it.
                for page in parked.keys where parked[page]?.job != nil { parked[page]?.job = nil }
                await stopJob()
            }
            return
        }
        await holdParked(client: client)
        let serial = switches
        guard let current = job else {
            guard !isPaused, Date().timeIntervalSince(lastProbe) >= Self.probeInterval else { return }
            lastProbe = Date()
            if let picked {
                await open(picked, client: client)
                return
            }
            guard let probe = await video.probeMedia(), serial == switches else { return }
            if let unfetchable = probe.problem {
                problem = unfetchable
                return
            }
            guard !failedPages.contains(Self.failure(probe.page, step)) else { return }
            await startJob(for: probe, client: client)
            return
        }
        // The other mode: what it shows goes, and the next tick starts the
        // video again as this mode makes it.
        if current.keeps != keeps() {
            await leaveVideo()
            lastProbe = .distantPast
            return
        }
        // A processed video chosen again after its tab was closed: Load opens
        // it anew, from what the host kept. The tab in Chrome is another's.
        if let picked {
            guard !isPaused else { return }
            await leaveVideo()
            guard serial == switches else { return }
            await open(picked, client: client)
            return
        }
        if Date().timeIntervalSince(lastProbe) >= Self.probeInterval {
            lastProbe = Date()
            let probe = await video.probeMedia()
            if let probe, Self.isAnotherVideo(probe, than: current) {
                guard job?.id == current.id else { return }
                if probe.tabID != current.tabID {
                    foundAnother(probe, than: current)
                    return
                }
                // The same tab on another page, the next episode say: its
                // job goes with its captions, and the new one's starts at
                // once, unless held, which takes from the host's cache
                // whatever was made of it before.
                ActivityLog.tell("Another video: leaving the one before, and its captions")
                shownPage = probe.page
                await leaveVideo()
                guard serial == switches, !isPaused else { return }
                if let unfetchable = probe.problem {
                    problem = unfetchable
                    return
                }
                guard !failedPages.contains(Self.failure(probe.page, step)) else { return }
                await startJob(for: probe, client: client)
                return
            } else if probe != nil {
                isFinding = false
            }
        }
        if current.step != step {
            // Another step was chosen: this job goes, and the next tick
            // starts the chosen one over the audio the host kept. The host
            // keeps it only once the fetch has ended unstopped, so while the
            // audio is still coming the job is held (the GPU let go, the
            // fetch going on) and the switch waits for it.
            if current.keeps, let status = try? await client.prefetchStatus(job: current.id, since: current.seenLines),
               status.fetching == true {
                guard job?.id == current.id else { return }
                job?.fetched = max(status.fetched, 0)
                if !current.paused, (try? await client.setPrefetch(job: current.id, paused: true)) != nil {
                    job?.paused = true
                    ActivityLog.tell("Step \(step.title) starts once the video is fetched")
                }
                return
            }
            speech = []
            events = SoundEvents()
            words = []
            speakers = []
            others = []
            forgetPicks()
            selection = nil
            await stopJob()
            return
        }
        if current.paused != isPaused {
            let paused = isPaused
            do {
                try await client.setPrefetch(job: current.id, paused: paused)
                change(current.id) { $0.paused = paused }
            } catch let error as ASRClient.ClientError where error.isNoSuchJob {
                forgetJob(current.id)
                return
            } catch {
                print("step \(paused ? "pause" : "resume"): \(error.localizedDescription)")
                return
            }
        }
        do {
            let status = try await client.prefetchStatus(job: current.id, since: current.seenLines)
            guard var updated = job, updated.id == current.id else { return }
            // The captions the step's speech finder led to, on the caption
            // list as production's would be.
            if !status.lines.isEmpty {
                engine.add(status.lines, tabID: current.tabID, url: current.page)
            }
            updated.seenLines = status.count
            // At once: gone over from before the rest is in, the video is
            // not given these again when it is gone back to.
            job?.seenLines = status.count
            if let video = status.video, pickBook?.video != video {
                openPicks(of: video)
            }
            if let captions = status.captions, captions != updated.captions {
                updated.captions = captions
                if captions == "done" {
                    ActivityLog.tell("Step \(current.step.title): \(status.count) captions, the whole video")
                    await refreshProcessed()
                    guard job?.id == current.id else { return }
                } else if captions.hasPrefix("failed") {
                    ActivityLog.tell("Step \(current.step.title): captions \(captions)")
                    // Said under the captions too: they stop there, which
                    // would otherwise look like silence.
                    problem = "Captioning stopped: \(captions.dropFirst("failed: ".count))"
                }
            }
            updated.fetched = max(status.fetched, 0)
            updated.ready = max(status.ready, 0)
            updated.stretches = status.stretches ?? []
            updated.duration = status.duration ?? updated.duration
            updated.state = status.state
            if status.cached == true, !updated.cached {
                updated.cached = true
                ActivityLog.tell("The host had the video's audio from before: no fetch")
            }
            let analysed = status.analysed ?? 0
            let worded = status.worded ?? 0
            if analysed > updated.analysed || status.state == "done" && analysed != updated.analysed
                || worded > updated.worded || (status.aligned ?? false) != updated.aligned
                || (status.speakers ?? false) != updated.spoken || (status.spoken ?? 0) != updated.spokenTo
                || (status.others ?? 0) != updated.others {
                let findings = try await client.stepFindings(job: current.id)
                guard job?.id == current.id else { return }
                speech = findings.stretches
                events = findings.soundEvents
                words = findings.words ?? []
                speakers = findings.speakers ?? []
                others = findings.others ?? []
                updated.others = status.others ?? 0
                updated.analysed = findings.analysed
                updated.worded = findings.worded ?? 0
                updated.aligned = findings.aligned ?? false
                updated.spoken = status.speakers ?? false
                updated.spokenTo = status.spoken ?? 0
            }
            updated.othersReady = status.othersReady ?? true
            updated.cut = status.cut
            updated.cutting = status.cutting.flatMap { $0.count == 2 && $0[0] <= $0[1] ? $0[0]...$0[1] : nil }
            updated.telling = status.telling.flatMap { $0.count == 2 && $0[0] <= $0[1] ? $0[0]...$0[1] : nil }
            if let bundle = status.bundle, bundle != updated.bundle {
                if let news = Self.phoneCopyNews(from: updated.bundle, to: bundle) { ActivityLog.tell(news) }
                updated.bundle = bundle
            }
            updated.bundleFetched = status.bundleFetched ?? 0
            if let news = Self.phoneAddressNews(
                fromURL: updated.bundleURL, error: updated.bundleServeError,
                toURL: status.bundleURL, error: status.bundleServeError
            ) {
                ActivityLog.tell(news)
            }
            updated.bundleURL = status.bundleURL
            updated.bundleServeError = status.bundleServeError
            updated.running = status.running ?? []
            job = updated
            if status.state == "failed" {
                ActivityLog.tell("Step \(current.step.title) failed: \(status.error ?? "unknown")")
                problem = "The host couldn't fetch this video: \(status.error ?? "no reason given")"
                failedPages.insert(Self.failure(current.page, current.step))
                job = nil
            }
        } catch let error as ASRClient.ClientError where error.isNoSuchJob {
            forgetJob(current.id)
        } catch {
            print("step status: \(error.localizedDescription)")
        }
    }

    // MARK: The video kept for the phone

    /// Whether the host can be asked to keep the job's video for the
    /// phone: the step's captions have reached the end, the other
    /// recognizers' versions with them, and it is not fetching the video
    /// already.
    var canKeepForPhone: Bool {
        guard let job else { return false }
        return job.captions == "done" && job.othersReady && job.bundle != "running"
    }

    /// The captions are done and the host is still on the other versions.
    var isMakingVersions: Bool {
        guard let job else { return false }
        return job.captions == "done" && !job.othersReady
    }

    /// What to tell when the host's word on the phone's copy changes;
    /// nothing for the states the control itself shows.
    static func phoneCopyNews(from old: String, to new: String) -> String? {
        guard new != old else { return nil }
        if new == "done" { return "The video is on the host for the iPhone, with its captions" }
        if new.hasPrefix("failed") { return "Keeping the video for the iPhone \(new)" }
        return nil
    }

    /// What to tell when the host's word on where the phone fetches its
    /// videos changes: the address once the host serves them, the reason
    /// once it could not; nothing for the same word again.
    static func phoneAddressNews(fromURL oldURL: String?, error oldError: String?, toURL url: String?, error: String?)
        -> String?
    {
        if let url, url != oldURL {
            return "The iPhone app fetches the host's videos from \(url): enter it as the host in its Settings"
        }
        if let error, error != oldError {
            return "The host could not serve its videos to the iPhone (\(error)): "
                + "let the server's user run tailscale with sudo without a password, or serve the dev cache folder yourself"
        }
        return nil
    }

    /// Why the host would not keep the video, until read.
    var keepRefusal: String?

    /// Has the host keep the job's video for the phone, with its captions:
    /// fetched as it is, beside the audio in the dev cache, with the tab's
    /// title for the phone's list. Dev mode only, as the whole cache is.
    func keepForPhone() {
        guard let client = engine.client, let current = job else { return }
        let title = video.tabs.first { $0.id == current.tabID }?.title
            ?? video.pinned.flatMap { $0.id == current.tabID ? $0.title : nil }
        Task {
            // The media playing on the page now goes with the ask, not the
            // one the job began with: a job restored from the cache never
            // fetched its link, which may be a pre-roll ad's. The host
            // judges its length against the captions.
            let playing = await video.probeMedia().flatMap { $0.page == current.page ? $0 : nil }
            do {
                _ = try await client.keepForPhone(
                    job: current.id, title: title, url: playing?.mediaURL, duration: playing?.duration
                )
                if job?.id == current.id {
                    job?.bundle = "running"
                    job?.bundleFetched = 0
                }
                ActivityLog.tell("Keeping the video for the iPhone: the host is fetching it as it is")
            } catch {
                keepRefusal = error.localizedDescription
                ActivityLog.tell("Could not keep the video for the iPhone: \(error.localizedDescription)")
            }
        }
    }

    /// Has the host forget the phone's copy of the job's video, the video
    /// and its captions beside it, keeping the audio and the findings.
    func forgetPhoneCopy() {
        guard let client = engine.client, let current = job else { return }
        Task {
            do {
                let count = try await client.clearDevCache(page: current.page, bundleOnly: true)
                if job?.id == current.id {
                    job?.bundle = "none"
                    job?.bundleFetched = 0
                }
                ActivityLog.tell(
                    count == 0 ? "The host had no copy of this video for the iPhone"
                        : "The host forgot the iPhone's copy of this video"
                )
            } catch {
                ActivityLog.tell("Could not forget the iPhone's copy: \(error.localizedDescription)")
            }
        }
    }

    /// A processed video opened in Chrome and its job started: the host
    /// has its audio, so the page need not give a way to it.
    private func open(_ picked: ProcessedVideo, client: ASRClient) async {
        let serial = switches
        let opened = await video.open(picked)
        // Another video chosen meanwhile: the tab is left as it is.
        guard serial == switches else { return }
        self.picked = nil
        guard let tab = opened else {
            ActivityLog.tell("Could not open the video in Chrome")
            problem = "Chrome could not open this video."
            isPaused = true
            return
        }
        video.pin(tab)
        await startJob(
            url: nil, page: picked.page, headers: [:], duration: picked.duration, tabID: tab.id, title: picked.title,
            client: client
        )
    }

    private func startJob(for probe: MediaProbe, client: ASRClient) async {
        // The site's pre-roll ad, playing before the episode (as the next
        // episode starts by itself): skipped to its end, so the player goes
        // on to the episode, and the job waits for a probe that finds it.
        if probe.isAd {
            video.send(.end)
            if skippedAdPage != probe.page {
                skippedAdPage = probe.page
                ActivityLog.tell("Skipping the site's ad before the video")
            }
            return
        }
        // Come upon again, a video gone over from goes on.
        if let kept = parked[probe.page], kept.job != nil, kept.keeps == keeps() {
            let wasPaused = isPaused
            show(page: probe.page, tabID: probe.tabID)
            isPaused = wasPaused
            return
        }
        let title = video.tabs.first { $0.id == probe.tabID }?.title
            ?? video.pinned.flatMap { $0.id == probe.tabID ? $0.title : nil }
        await startJob(
            url: probe.mediaURL, page: probe.page, headers: probe.fetchHeaders, duration: probe.duration, tabID: probe.tabID,
            title: title, client: client
        )
    }

    private func startJob(
        url: String?, page: String, headers: [String: String], duration: Double?, tabID: Int, title: String?,
        client: ASRClient
    ) async {
        let step = step
        let keeps = keeps()
        let serial = switches
        do {
            let id = try await client.startPrefetch(
                url: url, page: page, headers: headers, duration: duration, start: 0, step: step.rawValue,
                title: keeps ? title : nil, keep: keeps
            )
            let started = Job(id: id, tabID: tabID, page: page, step: step, duration: duration, keeps: keeps)
            guard serial == switches else {
                // Another video chosen while the host was asked: this one
                // is held, to go back to; or, gone back to already, shown.
                if shownPage == page, job == nil, keeps == self.keeps() {
                    job = started
                } else {
                    parked[page] = ParkedRun(job: started, keeps: keeps)
                }
                return
            }
            job = started
            parked[page] = nil
            shownPage = page
            problem = nil
            // The list shows this step's captions alone.
            engine.clear()
            speech = []
            events = SoundEvents()
            words = []
            speakers = []
            others = []
            forgetPicks()
            selection = nil
            cursor = nil
            cursorArmed = false
            let length = duration.map { ", \(Self.clock($0)) long" } ?? ""
            ActivityLog.tell("Step \(step.title): fetching the whole video\(length), from its start")
            print("step \(step.rawValue) \(id): \(url ?? page)")
            // Incognito asks the host for nothing it keeps.
            guard !keeps || referencePage != page else { return }
            reference = []
            referencePage = nil
            guard keeps else { return }
            let lines = await client.reference(page: page)
            if job?.id == id {
                reference = lines
                referencePage = page
            } else if parked[page]?.job?.id == id {
                parked[page]?.reference = lines
                parked[page]?.referencePage = page
            }
            if !lines.isEmpty {
                ActivityLog.tell("\(lines.count) official subtitle lines to set beside the captions")
            }
        } catch {
            guard serial == switches else { return }
            ActivityLog.tell("Step \(step.title) could not start: \(error.localizedDescription)")
            problem = "The host couldn't start fetching this video: \(error.localizedDescription)"
            failedPages.insert(Self.failure(page, step))
        }
    }

    /// The tab looked for again came out another than the job's. Chosen
    /// with "Find the video", it is gone over to as one chosen by name is;
    /// found because the job's tab was closed, it is started at once,
    /// unless captioning is held, and nothing is touched in Chrome.
    private func foundAnother(_ probe: MediaProbe, than current: Job) {
        let chosen = isFinding, wasPaused = isPaused
        isFinding = false
        let title = video.tabs.first { $0.id == probe.tabID }?.title ?? probe.page
        show(page: probe.page, tabID: probe.tabID)
        if chosen {
            video.switchTo(ChromeScript.Tab(id: probe.tabID, title: title, url: probe.page), from: current.tabID)
            playsOnStart = isPaused
        } else if !wasPaused {
            isPaused = false
        }
    }

    /// Whether `probe` is of another video than the job's: another tab, or
    /// another page in its tab.
    nonisolated static func isAnotherVideo(_ probe: MediaProbe, than job: Job) -> Bool {
        probe.tabID != job.tabID || probe.page != job.page
    }

    /// Stops the job and clears what it showed, its captions too, for
    /// another video to take its place.
    private func leaveVideo() async {
        // The job last, as the host is waited for: another video may be
        // shown by the time it answers.
        engine.clear()
        problem = nil
        speech = []
        events = SoundEvents()
        words = []
        speakers = []
        others = []
        forgetPicks()
        selection = nil
        cursor = nil
        cursorArmed = false
        await stopJob()
    }

    /// Holds the job on the host, the server kept by Stop: the work waits,
    /// the audio still fetched, until Start lets it go on.
    private func holdJob(client: ASRClient) async {
        guard let current = job, !current.paused else { return }
        player.stop()
        do {
            try await client.setPrefetch(job: current.id, paused: true)
            if job?.id == current.id {
                job?.paused = true
                job?.running = []
            }
        } catch {
            print("step pause: \(error.localizedDescription)")
        }
    }

    private func stopJob() async {
        guard let job else { return }
        self.job = nil
        player.stop()
        await (engine.client ?? engine.heldClient)?.stopPrefetch(job: job.id)
        letGoIdleHost()
    }

    /// The official subtitle lines matched to `caption`, joined, or nil.
    func official(for caption: Caption) -> String? {
        guard !reference.isEmpty else { return nil }
        let key = [engine.captions.count, engine.captions.first?.id ?? -1, engine.captions.last?.id ?? -1, reference.count]
        if matched.key != key {
            matched = (key, Self.match(reference, to: engine.captions))
        }
        return matched.lines[caption.id].map { $0.joined(separator: " ") }
    }

    /// What the other recognizers heard over `caption`, as each is shown:
    /// those that have heard it, in OtherHearing.versions's order.
    /// Each as a caption of its own, for analysing: the caption's moment,
    /// and an id of its own no caption has (below zero).
    func others(for caption: Caption) -> [(label: String, sentence: Caption)] {
        Self.heard(others, over: caption).enumerated().map { index, other in
            let ruby = otherRuby[other.text] ?? Furigana.annotate(other.text)
            otherRuby[other.text] = ruby
            let sentence = Caption(
                id: Self.otherID(of: caption.id, index), japanese: other.text, ruby: ruby, english: other.english,
                moment: caption.moment
            )
            return (other.label, sentence)
        }
    }

    /// The id the `index`th other recognizer's line under caption `id` is
    /// analysed by: below zero, apart from every caption's and each other's.
    nonisolated static func otherID(of id: Int, _ index: Int) -> Int {
        -(id * (OtherHearing.versions.count + 1) + index + 1)
    }

    // MARK: Picks

    /// The recognizer picked for `caption`, or `Pick.typedName` for text
    /// typed in place of theirs.
    func pickedVersion(for caption: Caption) -> String? {
        caption.shownPick(pick(of: caption), hasOthers: !Self.heard(others, over: caption).isEmpty)
    }

    /// The text typed for `caption`, as a caption of its own for analysing:
    /// its moment, an id after its others', and the translation once there
    /// is one.
    func typed(for caption: Caption) -> Caption? {
        guard case .typed(let text, let english) = pick(of: caption) else { return nil }
        let ruby = typedRuby[text] ?? Furigana.annotate(text)
        typedRuby[text] = ruby
        return Caption(
            id: Self.otherID(of: caption.id, OtherHearing.versions.count), japanese: text, ruby: ruby, english: english,
            moment: caption.moment
        )
    }

    private func pick(of caption: Caption) -> Pick? {
        caption.moment.flatMap { picks[PickClient.place(of: $0.seconds)] }
    }

    /// `name`'s text is the caption's from now on; nil takes the pick back,
    /// and the host's choice is shown again.
    func pick(_ name: String?, for caption: Caption) {
        pick(name.map(Pick.recognizer), for: caption)
    }

    /// `text` is the caption's from now on, in place of every recognizer's,
    /// translated and kept by the host; blank, the pick is taken back.
    /// Incognito has no typing: it keeps nothing.
    func type(_ text: String, for caption: Caption) {
        guard pickBook != nil else { return }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        pick(text.isEmpty ? nil : .typed(text), for: caption)
    }

    private func pick(_ pick: Pick?, for caption: Caption) {
        guard let moment = caption.moment else { return }
        let pick = caption.pickToKeep(pick)
        let place = PickClient.place(of: moment.seconds)
        if let pickBook {
            pickBook.pick(pick, at: place)
        } else if !keeps() {
            picks[place] = pick
        }
    }

    /// The captions were cleared: Incognito's picks, in memory alone, go
    /// with them; Default's stay with the video on the host.
    func captionsCleared() {
        if !keeps() { picks = [:] }
    }

    /// What the host holds now: back at the app, a pick may have been made
    /// on the phone.
    func refreshPicks() {
        guard let pickBook else { return }
        Task { await pickBook.refresh() }
    }

    private func openPicks(of video: String) {
        let client = PickClient.over(
            host: engine.client?.baseURL, video: video, language: AppSettings.serverConfig.target.rawValue
        )
        let book = PickBook(video: video, client: client)
        book.onChange = { [weak self, weak book] picks in
            guard let self else { return }
            if pickBook === book {
                self.picks = picks
            } else if let page = parked.first(where: { $0.value.pickBook === book })?.key {
                parked[page]?.picks = picks
            }
        }
        pickBook = book
        picks = [:]
        Task { await book.refresh() }
    }

    private func forgetPicks() {
        pickBook = nil
        picks = [:]
    }

    /// The one of `others` heard over `caption`'s own stretch (the host
    /// tells each by the caption's times), as `others(for:)` gives it: each
    /// recognizer but the one the caption is.
    nonisolated static func heard(_ others: [OtherHearing], over caption: Caption) -> [(label: String, text: String, english: String)] {
        guard let moment = caption.moment, let end = moment.end,
              let heard = others.first(where: { abs($0.start - moment.seconds) < 0.01 && abs($0.end - end) < 0.01 })
        else { return [] }
        return OtherHearing.versions.compactMap { shown in
            guard shown.label != caption.ownRecognizer else { return nil }
            return heard[keyPath: shown.text].map { (shown.label, $0, heard[keyPath: shown.english] ?? "") }
        }
    }

    /// Each official line given to the caption it overlaps most in time,
    /// when they overlap by 0.3 s or half the shorter of the two: by
    /// caption id, the lines in order. A line overlapping no caption is
    /// left out.
    nonisolated static func match(_ lines: [ReferenceLine], to captions: [Caption]) -> [Int: [String]] {
        var result: [Int: [String]] = [:]
        for line in lines {
            var best: (id: Int, overlap: Double)?
            for caption in captions {
                guard let moment = caption.moment, let end = moment.end else { continue }
                let overlap = min(end, line.end) - max(moment.seconds, line.start)
                let shorter = min(end - moment.seconds, line.end - line.start)
                guard overlap > 0, overlap >= min(0.3, shorter / 2) else { continue }
                if best == nil || overlap > best!.overlap { best = (caption.id, overlap) }
            }
            if let best { result[best.id, default: []].append(line.text) }
        }
        return result
    }

    /// "4:05.3", a place in the video to the tenth, as the host tells it.
    nonisolated static func clock(_ seconds: Double) -> String {
        let tenths = Int((max(seconds, 0) * 10).rounded())
        return String(format: "%d:%04.1f", tenths / 600, Double(tenths % 600) / 10)
    }
}
