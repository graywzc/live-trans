import AVFoundation
import Observation

/// Says a dictionary entry's word: jisho.org's recording of it where it has
/// one, and otherwise the system's Japanese voice reading its kana. The
/// recording is fetched when asked for and nothing of it is kept. An entry
/// jisho.org didn't give, the phone's, has its recording looked for on
/// jisho.org then too.
@MainActor
@Observable
final class Pronouncer: NSObject, AVAudioPlayerDelegate {
    static let shared = Pronouncer()

    /// The word being fetched or heard, as `key(of:)` has it.
    private(set) var playing: String?

    /// jisho.org's recordings for a search, by word and reading.
    @ObservationIgnored var find: (String) async -> [String: URL] = {
        await Jisho.recordings(for: $0, session: URLSession(configuration: .ephemeral))
    }
    /// The recording at an address.
    @ObservationIgnored var fetch: (URL) async throws -> Data = Pronouncer.download
    /// The text in the system's Japanese voice, as a WAV file; nil without
    /// such a voice.
    @ObservationIgnored var synthesize: (String) async -> Data? = Pronouncer.speech
    /// Starts an audio file playing on the device; false if it can't be.
    /// `finished()` is called when it ends.
    @ObservationIgnored var start: (Pronouncer, Data, String?) -> Bool = { $0.startPlayer($1, on: $2) }

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var player: AVAudioPlayer?

    static func key(of entry: DictionaryEntry) -> String {
        "\(entry.headword):\(entry.reading)"
    }

    func isPlaying(_ entry: DictionaryEntry) -> Bool {
        playing == Self.key(of: entry)
    }

    /// Says the entry's word, in place of whatever was being said. With
    /// `findingRecording`, an entry without a recording is one nobody has
    /// asked jisho.org about yet.
    func play(_ entry: DictionaryEntry, findingRecording: Bool = false) {
        stop()
        let key = Self.key(of: entry)
        playing = key
        task = Task {
            let device = PronunciationOutput.deviceUID()
            var audio = entry.audio
            if audio == nil, findingRecording {
                audio = await find(entry.headword)[key]
                guard !Task.isCancelled else { return }
            }
            if let url = audio, let recording = try? await fetch(url), !Task.isCancelled,
               start(self, recording, device) {
                return
            }
            guard !Task.isCancelled else { return }
            if let speech = await synthesize(entry.spoken), !Task.isCancelled, start(self, speech, device) {
                return
            }
            if !Task.isCancelled, playing == key { playing = nil }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        playing = nil
    }

    /// What was started has been heard to its end.
    func finished() {
        player = nil
        playing = nil
    }

    private func startPlayer(_ data: Data, on deviceUID: String?) -> Bool {
        guard let player = try? AVAudioPlayer(data: data) else { return false }
        #if os(macOS)
        if let deviceUID { player.currentDevice = deviceUID }
        #endif
        player.delegate = self
        guard player.play() else { return false }
        self.player = player
        return true
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            if player === self.player { self.finished() }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            if player === self.player { self.finished() }
        }
    }

    private static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    /// The voice's samples are collected rather than spoken, so that they
    /// can be played on a device of our choosing, which the synthesizer
    /// has no say in.
    static func speech(_ text: String) async -> Data? {
        guard let voice = AVSpeechSynthesisVoice(language: "ja-JP") else { return nil }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        let synthesizer = AVSpeechSynthesizer()
        let collected = SpeechSamples()
        let samples: (rate: Double, samples: [Int16]) = await withCheckedContinuation { continuation in
            // A voice that never answers is not waited for.
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if let result = collected.finish() { continuation.resume(returning: result) }
            }
            synthesizer.write(utterance) { buffer in
                // The last buffer is an empty one.
                if let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 {
                    collected.append(pcm)
                } else if let result = collected.finish() {
                    continuation.resume(returning: result)
                }
            }
        }
        _ = synthesizer
        return samples.samples.isEmpty ? nil : wav(samples.samples, sampleRate: samples.rate)
    }

    /// 16-bit PCM, one channel, as a WAV file.
    nonisolated static func wav(_ samples: [Int16], sampleRate: Double) -> Data {
        func bytes<T: FixedWidthInteger>(_ value: T) -> Data {
            withUnsafeBytes(of: value.littleEndian) { Data($0) }
        }
        let size = UInt32(samples.count * 2)
        let rate = UInt32(sampleRate)
        var data = Data("RIFF".utf8) + bytes(36 + size) + Data("WAVEfmt ".utf8)
        data += bytes(UInt32(16)) + bytes(UInt16(1)) + bytes(UInt16(1)) + bytes(rate) + bytes(rate * 2)
        data += bytes(UInt16(2)) + bytes(UInt16(16)) + Data("data".utf8) + bytes(size)
        for sample in samples { data += bytes(sample) }
        return data
    }
}

/// The first channel of a voice's buffers, as they come on its own thread.
private final class SpeechSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var rate = 0.0
    private var samples: [Int16] = []
    private var isFinished = false

    func append(_ buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength)
        // Interleaved channels sit side by side in the one buffer.
        let stride = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
        var added: [Int16] = []
        added.reserveCapacity(count)
        if let floats = buffer.floatChannelData?[0] {
            for index in 0..<count {
                added.append(Int16(max(-1, min(1, floats[index * stride])) * 32767))
            }
        } else if let shorts = buffer.int16ChannelData?[0] {
            for index in 0..<count { added.append(shorts[index * stride]) }
        } else if let longs = buffer.int32ChannelData?[0] {
            for index in 0..<count { added.append(Int16(truncatingIfNeeded: longs[index * stride] >> 16)) }
        }
        lock.withLock {
            rate = buffer.format.sampleRate
            samples += added
        }
    }

    /// What was collected, once: nil if it has been handed over already.
    func finish() -> (rate: Double, samples: [Int16])? {
        lock.withLock {
            guard !isFinished else { return nil }
            isFinished = true
            return (rate, samples)
        }
    }
}
