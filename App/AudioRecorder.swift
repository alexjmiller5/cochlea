import AVFoundation
import ShazamKit
import OSLog
#if os(iOS)
import UIKit
#endif

struct PlaybackStartFailure: LocalizedError {
    var errorDescription: String? { "Could not start recording during playback." }
}

/// iOS would not let this run start the microphone. The next run usually may: the
/// Capture Song shortcut asks for a signal instead of this error and runs the action again.
struct StartRefused: LocalizedError {
    let underlying: Error
    var errorDescription: String? { underlying.localizedDescription }
}

struct CapturedAudio {
    let signature: SHSignature
    var metadata: MatchMetadata? = nil
    /// The whole recording as AAC, kept with the capture so it can be exported.
    var recording: URL? = nil
}

// The audio tap and Shazam callbacks run outside the main actor. The lock also
// makes the saved signature a consistent snapshot when capture finishes.
final class StreamingAudio: NSObject, SHSessionDelegate, @unchecked Sendable {
    let session: SHSession
    private let generator = SHSignatureGenerator()
    private let lock = NSLock()
    private var active = true
    private var generatedSeconds = 0.0
    private var metadata: MatchMetadata?
    private var onMatch: (() -> Void)?
    private let recordingURL: URL?
    private var recording: AVAudioFile?

    init(session: SHSession = SHSession(), recordingURL: URL? = nil) {
        self.session = session
        self.recordingURL = recordingURL
        super.init()
        session.delegate = self
    }

    // Best effort: a recording that cannot be written never costs the capture.
    private func record(_ buffer: AVAudioPCMBuffer) {
        guard let recordingURL else { return }
        if recording == nil {
            let format = buffer.format
            recording = try? AVAudioFile(forWriting: recordingURL, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount, AVEncoderBitRateKey: 96_000,
            ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        }
        try? recording?.write(from: buffer)
    }

    func start(onMatch: @escaping () -> Void) {
        lock.lock()
        self.onMatch = onMatch
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime?) throws {
        lock.lock()
        guard active else { lock.unlock(); return }
        record(buffer)
        // The saved signature stops at the catalog maximum; streaming keeps the whole buffer.
        let original = buffer.frameLength
        let rate = buffer.format.sampleRate
        let remaining = max(0, Int((CatalogLimits.maximumSeconds - generatedSeconds) * rate))
        if remaining < Int(original) { buffer.frameLength = AVAudioFrameCount(remaining) }
        defer { buffer.frameLength = original }
        if buffer.frameLength > 0 {
            do { try generator.append(buffer, at: time) }
            catch { lock.unlock(); throw error }
            generatedSeconds += Double(buffer.frameLength) / rate
        }
        lock.unlock()
        buffer.frameLength = original
        session.matchStreamingBuffer(buffer, at: time)
    }

    func finish() -> CapturedAudio {
        lock.lock()
        active = false
        onMatch = nil
        let written = recording != nil
        recording = nil // closes the file
        let audio = CapturedAudio(signature: generator.signature(), metadata: metadata,
                                  recording: written ? recordingURL : nil)
        lock.unlock()
        session.delegate = nil
        return audio
    }

    func session(_ session: SHSession, didFind match: SHMatch) {
        guard let metadata = match.mediaItems.first.flatMap(MatchMetadata.init) else { return }
        lock.lock()
        guard active else { lock.unlock(); return }
        self.metadata = metadata
        let callback = onMatch
        lock.unlock()
        callback?()
    }

    func session(_ session: SHSession, didNotFindMatchFor signature: SHSignature, error: Error?) {
        if let error { RecognitionDiagnostics.log(error) }
        // A missed window or temporary network failure must not discard audio.
    }
}

@MainActor
final class AudioRecorder {
    private var continuation: CheckedContinuation<CapturedAudio, Error>?
    private var deadline: Task<Void, Never>?
    private var recordingID: UUID?
    private var requestingCapture = false

    #if os(iOS)
    private static var starts = 0
    static var otherAudioPlaying: Bool { AVAudioSession.sharedInstance().isOtherAudioPlaying }

    private struct NoPlaybackMatch: LocalizedError {
        var errorDescription: String? { "No song identified during playback. Nothing was saved." }
    }

    static func managedMatch() async throws -> MatchMetadata {
        let allowed = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
        guard allowed else { throw CaptureError.microphoneDenied }
        try Task.checkCancellation()
        let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "cochlea", category: "recognition")
        let session = SHManagedSession()
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            logger.notice("Managed playback capture timed out")
            session.cancel()
        }
        defer {
            deadline.cancel()
            session.cancel()
        }
        logger.notice("Managed playback capture started")
        let result = await withTaskCancellationHandler {
            await session.result()
        } onCancel: { session.cancel() }
        try Task.checkCancellation()
        switch result {
        case .match(let match):
            guard let metadata = match.mediaItems.first.flatMap(MatchMetadata.init) else { throw NoPlaybackMatch() }
            logger.notice("Managed playback capture matched")
            return metadata
        case .noMatch:
            logger.notice("Managed playback capture found no match")
            throw NoPlaybackMatch()
        case .error(let error, _):
            RecognitionDiagnostics.log(error)
            throw error
        }
    }

    // The engine returns a generic error for this audio-control refusal. Restrict
    // fallback to StartIO during existing playback, never a later recording error.
    static func startEngine(otherAudio: Bool, start: () throws -> Void) throws {
        do { try start() }
        catch let error as NSError where otherAudio && error.domain == "com.apple.coreaudio.avfaudio"
            && error.code == AVAudioSession.ErrorCode.unspecified.rawValue {
            throw PlaybackStartFailure()
        }
    }
    #endif

    /// A background start can be refused for a moment (the Live Activity that permits
    /// recording is still registering, a stale session): try again before failing the
    /// run. Playback refusal and cancellation are decisions, never retried.
    static func retrying<T>(attempts: Int = 6, delay: Duration = .milliseconds(400),
                            _ start: (Int) throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                let started = try start(attempt)
                if attempt > 0 { RecognitionDiagnostics.note("start attempt \(attempt) succeeded") }
                return started
            } catch let error where !(error is PlaybackStartFailure) && !(error is CancellationError) {
                let failure = error as NSError
                RecognitionDiagnostics.note("start attempt \(attempt) failed: \(failure.domain) \(failure.code)")
                attempt += 1
                guard attempt < attempts else { throw error }
                try await Task.sleep(for: delay)
            }
        }
    }

    /// Names a start that stayed refused; decisions and the app's own errors pass through.
    static func refusable<T>(_ start: () async throws -> T) async throws -> T {
        do { return try await start() }
        catch let error where !(error is PlaybackStartFailure) && !(error is CancellationError) && !(error is CaptureError) {
            throw StartRefused(underlying: error)
        }
    }

    func capture() async throws -> CapturedAudio {
        guard !requestingCapture, recordingID == nil else { throw CaptureError.alreadyRecording }
        requestingCapture = true
        defer { requestingCapture = false }
        let allowed = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
        guard allowed else { throw CaptureError.microphoneDenied }
        try Task.checkCancellation()
        let stream = StreamingAudio(recordingURL: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".m4a"))
        #if os(iOS)
        let audioSession = AVAudioSession.sharedInstance()
        let otherAudio = audioSession.isOtherAudioPlaying
        defer { try? audioSession.setActive(false, options: .notifyOthersOnDeactivation) }
        #endif
        #if os(iOS)
        RecognitionDiagnostics.note("starting: earlier starts \(Self.starts), app state \(UIApplication.shared.applicationState.rawValue), other audio \(otherAudio)")
        #endif
        let engine = try await Self.refusable { try await Self.retrying { _ in
            #if os(iOS)
            // Always mixable: from the background iOS refuses a non-mixable session ('!int'),
            // and after that refusal it refuses the mixable one too ('!pla') for the process.
            try audioSession.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
            try audioSession.setActive(true)
            #endif
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else { throw CaptureError.microphoneUnavailable }
            guard [48000, 44100, 32000, 16000].contains(format.sampleRate) else { throw CaptureError.invalidAudio }
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, time in
                do { try stream.append(buffer, at: time) }
                catch {
                    RecognitionDiagnostics.log(error)
                    Task { @MainActor in
                        if let id = self.recordingID { self.finish(id: id, stream: stream, error: error) }
                    }
                }
            }
            engine.prepare()
            do {
                #if os(iOS)
                try Self.startEngine(otherAudio: otherAudio) { try engine.start() }
                #else
                try engine.start()
                #endif
            } catch {
                input.removeTap(onBus: 0)
                throw error
            }
            return engine
        } }
        #if os(iOS)
        Self.starts += 1
        RecognitionDiagnostics.note("started")
        #endif
        defer {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        return try await capture(using: stream, start: {}, stop: {})
    }

    func capture(using stream: StreamingAudio, start: () throws -> Void,
                 stop: () -> Void, timeout: Duration = .seconds(15)) async throws -> CapturedAudio {
        guard recordingID == nil else { throw CaptureError.alreadyRecording }
        let id = UUID()
        recordingID = id
        let observer = NotificationCenter.default.addObserver(
            forName: Self.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard Self.isInterruptionBegan(notification) else { return }
            MainActor.assumeIsolated { self?.finish(id: id, stream: stream, error: CaptureError.recordingInterrupted) }
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            stop()
            if recordingID == id { recordingID = nil }
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                stream.start { [weak self] in
                    Task { @MainActor in self?.finish(id: id, stream: stream) }
                }
                deadline = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: timeout) }
                    catch { return }
                    self?.finish(id: id, stream: stream)
                }
                do { try start() }
                catch { finish(id: id, stream: stream, error: error) }
            }
        } onCancel: {
            Task { @MainActor in self.finish(id: id, stream: stream, error: CancellationError()) }
        }
    }

    #if os(iOS)
    static let interruptionNotification = AVAudioSession.interruptionNotification
    nonisolated static func isInterruptionBegan(_ notification: Notification) -> Bool {
        (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
    }
    #else
    // macOS has no audio session; engine configuration changes are the equivalent interruption.
    static let interruptionNotification = Notification.Name.AVAudioEngineConfigurationChange
    nonisolated static func isInterruptionBegan(_ notification: Notification) -> Bool { true }
    #endif

    private func finish(id: UUID, stream: StreamingAudio, error: Error? = nil) {
        guard recordingID == id, let continuation else { return }
        self.continuation = nil
        deadline?.cancel()
        deadline = nil
        let audio = stream.finish()
        if audio.signature.duration >= CatalogLimits.minimumSeconds { continuation.resume(returning: audio) }
        else {
            audio.recording.map { try? FileManager.default.removeItem(at: $0) }
            continuation.resume(throwing: error ?? CaptureError.invalidAudio)
        }
    }
}
