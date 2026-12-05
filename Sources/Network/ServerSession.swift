import Foundation

struct ServerConfig: Equatable {
    /// An ssh target, as it would be typed after `ssh`. May be an alias that
    /// only exists in ~/.ssh/config.
    var sshHost: String
    var port: Int
    var remoteDir: String
    var remotePython: String
    var idleTimeout: Int
    var target = Target.english
    /// Whether the server writes its log, server.log on the host: in dev
    /// mode. In production it writes none and the last one is deleted, so
    /// nothing of a session is left there.
    var keepsLog = true

    /// The language the captions are translated into, as the server's
    /// `--target` names it.
    enum Target: String, CaseIterable, Identifiable {
        case english = "en"
        case chinese = "zh"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .english: "English"
            case .chinese: "Chinese (Simplified)"
            }
        }
    }

    var launchCommand: String {
        let log = keepsLog ? "\(remoteDir)/server.log" : "/dev/null"
        // English is the server's own default: left unsaid, so a server from
        // before the option still starts.
        let target = target == .english ? "" : "--target \(target.rawValue) "
        // setsid plus redirecting all three fds fully detaches the server, so
        // dropping the ssh connection cannot take it down.
        return "cd \(remoteDir) && "
            + (keepsLog ? "" : "rm -f server.log && ")
            + "setsid nohup \(remotePython) asr_server.py --host 0.0.0.0 --port \(port) "
            + "--idle-timeout \(idleTimeout) \(target)< /dev/null > \(log) 2>&1 & "
            + "disown; echo started"
    }
}

/// A video whose captions the host keeps from Default.
struct ProcessedVideo: Decodable, Equatable, Identifiable {
    let id: String
    let page: String
    var title = ""
    var duration: Double?

    var label: String { title.isEmpty ? page : title }

    /// What the host lists: read over ssh, as with no server up there is
    /// nothing else to ask. The server writes it (write_video_index).
    static let listCommand = "cat ~/livetrans/devcache/videos.json 2>/dev/null || echo '[]'"

    /// The list on `host`, or nil when it cannot be read.
    static func list(host: String) async -> [ProcessedVideo]? {
        guard !host.isEmpty, let text = await SSH.output(host: host, command: listCommand) else { return nil }
        return decoded(from: Data(text.utf8))
    }

    static func decoded(from data: Data) -> [ProcessedVideo]? {
        try? JSONDecoder().decode([ProcessedVideo].self, from: data)
    }
}

/// Has the host forget what dev mode kept, over ssh, so it needs no server
/// up: the server's own --forget-cache, which also stops a phone copy being
/// fetched and lists what is left.
enum KeptVideos {
    static func forgetCommand(config: ServerConfig, page: String?) -> String {
        "cd \(config.remoteDir) && \(config.remotePython) asr_server.py --forget-cache"
            + (page.map { " --page " + SSH.quoted($0) } ?? "")
    }

    /// How many videos the host forgot: the one at `page`, or every one;
    /// nil when it could not be asked.
    static func forget(config: ServerConfig, page: String?) async -> Int? {
        guard !config.sshHost.isEmpty,
              let text = await SSH.output(host: config.sshHost, command: forgetCommand(config: config, page: page)) else {
            return nil
        }
        return cleared(from: text)
    }

    /// The count in the command's answer, its last line.
    static func cleared(from text: String) -> Int? {
        struct Answer: Decodable { var cleared: Int }
        let last = text.split(separator: "\n").last.map(String.init) ?? ""
        return (try? JSONDecoder().decode(Answer.self, from: Data(last.utf8)))?.cleared
    }
}

enum SSH {
    static let baseArguments = ["-n", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]

    /// `text` as one word for the remote shell.
    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func process(host: String, command: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = baseArguments + [host, command]
        process.standardInput = FileHandle.nullDevice
        return process
    }

    /// Run a command to completion. Returns nil if ssh could not be started or
    /// exited non-zero.
    static func output(host: String, command: String) async -> String? {
        let process = process(host: host, command: command)
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { continuation in
            process.terminationHandler = { finished in
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                let text = String(decoding: data, as: UTF8.self)
                continuation.resume(returning: finished.terminationStatus == 0 ? text : nil)
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(returning: nil)
            }
        }
    }
}

/// Keeps the GPU server up while the app is captioning. The server is started
/// detached over ssh, a heartbeat says "still here", /shutdown releases the GPU
/// on a clean stop, and the server's own idle timeout (three heartbeats
/// missed) covers a crash or a closed lid.
///
/// Detached matters: an earlier design kept the ssh connection open and let
/// SIGHUP stop the server, and any network blip then killed it mid-session.
actor ServerSession {
    enum SessionError: LocalizedError {
        case invalidHost
        case launchFailed(host: String, reason: String)
        case startupTimedOut

        var errorDescription: String? {
            switch self {
            case .invalidHost:
                "Set the GPU server's ssh host in Settings."
            case .launchFailed(let host, let reason):
                "Could not start the GPU server on \(host): \(reason)"
            case .startupTimedOut:
                "The GPU server was started but never became ready. See server.log on the host."
            }
        }
    }

    private static let heartbeatInterval: TimeInterval = 30
    private static let startupTimeout: TimeInterval = 180
    /// Don't hammer ssh when the host is genuinely down.
    private static let recoveryCooldown: TimeInterval = 30

    private let config: ServerConfig
    private var client: ASRClient?
    private var heartbeat: Task<Void, Never>?
    private var recovery: Task<Void, Never>?
    private var lastRecoveryAt = Date.distantPast

    init(config: ServerConfig) {
        self.config = config
    }

    /// Start the server if it isn't already running, and return a client for it.
    func start(onProgress: @Sendable (String) -> Void = { _ in }) async throws -> (ASRClient, ServerHealth) {
        let host = config.sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { throw SessionError.invalidHost }

        let address = await resolveAddress(host)
        guard let url = URL(string: "http://\(address):\(config.port)") else {
            throw SessionError.invalidHost
        }
        let client = ASRClient(baseURL: url)
        self.client = client

        if let health = await client.health(timeout: 3) {
            if health.translatesInto == config.target {
                // Up already: left by this app when it last went without
                // saying so, or started by hand. Used as it is, and shut
                // down with the rest when this session stops.
                adopt(client)
                return (client, health)
            }
            // Translating into another language: started again with this one.
            onProgress("Restarting GPU server for \(config.target.title)…")
            await client.shutdown()
            let gone = Date().addingTimeInterval(15)
            while Date() < gone, await client.health(timeout: 1) != nil {
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }

        onProgress("Starting GPU server on \(host)…")
        let health = try await launch(client)
        startHeartbeat(client)
        return (client, health)
    }

    /// Takes a server found up as this session's own.
    func adopt(_ client: ASRClient) {
        self.client = client
        startHeartbeat(client)
    }

    /// Try to bring the server back after a failed request. Returns at once;
    /// the restart runs in the background and is rate-limited, so a dead host
    /// costs one ssh attempt per cooldown rather than one per utterance.
    func ensureUp() {
        guard let client, recovery == nil,
              Date().timeIntervalSince(lastRecoveryAt) >= Self.recoveryCooldown
        else { return }
        lastRecoveryAt = Date()
        recovery = Task {
            defer { recovery = nil }
            if await client.health(timeout: 3) != nil { return }  // a transient blip
            _ = try? await launch(client)
        }
    }

    /// Release the GPU now: the server is shut down whoever started it,
    /// so nothing is left at work on the host once the app has stopped. (One
    /// found up used to be left for whoever started it, and then went on
    /// with its video until its idle timeout.)
    func stop() async {
        heartbeat?.cancel()
        heartbeat = nil
        recovery?.cancel()
        recovery = nil
        if let client {
            await client.shutdown()
        }
        client = nil
    }

    /// The ssh alias may only exist in ~/.ssh/config, so ask the host itself
    /// for an address HTTP can reach rather than assuming DNS knows the alias.
    private func resolveAddress(_ host: String) async -> String {
        let output = await SSH.output(host: host, command: "tailscale ip -4 2>/dev/null | head -1")
        let address = output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return address.isEmpty ? host : address
    }

    private func launch(_ client: ASRClient) async throws -> ServerHealth {
        // ssh keeps the session channel open even though the server is
        // detached, so don't wait on it: fire the command, poll for health,
        // then drop the ssh.
        let launcher = SSH.process(host: config.sshHost, command: config.launchCommand)
        let stderr = Pipe()
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = stderr
        do {
            try launcher.run()
        } catch {
            throw SessionError.launchFailed(host: config.sshHost, reason: error.localizedDescription)
        }
        defer {
            if launcher.isRunning { launcher.terminate() }
        }

        let deadline = Date().addingTimeInterval(Self.startupTimeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if let health = await client.health(timeout: 2) {
                return health
            }
            if !launcher.isRunning, launcher.terminationStatus != 0 {
                let data = stderr.fileHandleForReading.readDataToEndOfFile()
                let reason = String(decoding: data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw SessionError.launchFailed(
                    host: config.sshHost, reason: reason.isEmpty ? "ssh failed" : reason
                )
            }
            try await Task.sleep(nanoseconds: 1_500_000_000)
        }
        throw SessionError.startupTimedOut
    }

    /// Without this the server's idle timeout would fire during any quiet
    /// stretch: a paused video produces no transcription requests.
    private func startHeartbeat(_ client: ASRClient) {
        heartbeat?.cancel()
        heartbeat = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.heartbeatInterval * 1_000_000_000))
                if Task.isCancelled { return }
                _ = await client.health()
            }
        }
    }
}
