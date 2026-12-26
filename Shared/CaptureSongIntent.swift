import AppIntents
import Foundation

#if WIDGET_EXTENSION
typealias CaptureSongIntentKind = LiveActivityIntent
#elseif os(iOS)
typealias CaptureSongIntentKind = LiveActivityIntent & ForegroundContinuableIntent
#else
typealias CaptureSongIntentKind = AppIntent
#endif

struct CaptureSongIntent: CaptureSongIntentKind {
    static var title: LocalizedStringResource = "Capture song"
    static var description = IntentDescription("Identify music as you listen, or save an offline capture for automatic identification on your next online use.")
    static var openAppWhenRun = false

    #if os(iOS)
    @Parameter(title: "Return Shazam fallback signal", default: false)
    var allowShazamFallback: Bool
    #endif

    @Parameter(title: "Always use microphone recording", default: false)
    var recordAudioOnly: Bool

    @Parameter(title: "Return retry signal", default: false)
    var returnRetrySignal: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        return .result(value: try await captureValue())
    }

    @MainActor
    private func captureValue() async throws -> String {
        #if WIDGET_EXTENSION
        throw CaptureLaunchError.requiresAppProcess
        #else
        return try await captureValue(Runtime.controller.get())
        #endif
    }

    #if !WIDGET_EXTENSION
    @MainActor
    func captureValue(_ controller: CaptureController) async throws -> String {
        var requiresLiveActivity = false
        var managedPlayback = false
        #if os(iOS)
        if #available(iOS 18, *) {
            requiresLiveActivity = true
            managedPlayback = !recordAudioOnly && !allowShazamFallback
        }
        else { try await requestToContinueInForeground() }
        #endif
        let record: CaptureRecord
        do {
            record = try await controller.capture(requiresLiveActivity: requiresLiveActivity, managedPlayback: managedPlayback)
        } catch is PlaybackStartFailure {
            try Task.checkCancellation()
            #if os(iOS)
            if allowShazamFallback && !recordAudioOnly { return "COCHLEA_USE_SHAZAM" }
            #endif
            throw PlaybackStartFailure()
        } catch let refused as StartRefused {
            try Task.checkCancellation()
            guard returnRetrySignal else { throw refused }
            // The run that follows a refused one is usually allowed; give the system a moment.
            try await Task.sleep(for: .seconds(1))
            return "COCHLEA_RETRY"
        } catch is CancellationError {
            return "Capture canceled"
        }
        // Keep the run alive until the Dynamic Island has shown the result.
        await controller.recordingActivity?.waitUntilDismissed()
        if let title = record.title, let artist = record.artist { return "\(title) by \(artist)" }
        return "Capture saved"
    }
    #endif
}

#if os(iOS)
@available(iOS 18, *)
extension CaptureSongIntent: AudioRecordingIntent {}
#endif

#if WIDGET_EXTENSION
private enum CaptureLaunchError: LocalizedError {
    case requiresAppProcess
    var errorDescription: String? { "Open Cochlea and try again." }
}
#endif
