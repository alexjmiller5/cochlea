import AppIntents
import UniformTypeIdentifiers

struct ImportAudioIntent: AppIntent {
    static var title: LocalizedStringResource = "Save audio capture"
    static var description = IntentDescription("Save a recorded audio clip and automatically identify pending captures when online. Accepts clips up to 30 seconds.")
    static var openAppWhenRun = false

    @Parameter(title: "Audio")
    var audio: IntentFile

    static var parameterSummary: some ParameterSummary { Summary("Save \(\.$audio) as a song capture") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let controller = try Runtime.controller.get()
        if let url = audio.fileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            _ = try await controller.importAudio(url)
        } else {
            let data = audio.data
            guard !data.isEmpty, data.count <= 16 * 1024 * 1024 else { throw CaptureError.invalidAudio }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            _ = try await controller.importAudio(url)
        }
        return .result(value: "Capture saved")
    }
}

struct CaptureShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: CaptureSongIntent(),
                    phrases: ["Capture a song with \(.applicationName)", "Identify music with \(.applicationName)"],
                    shortTitle: "Capture song", systemImageName: "waveform")
    }
}

#if os(iOS)
import AVFoundation
#else
import CoreAudio
#endif
import Network
import OSLog

/// Check before starting an audio-recording intent, which can interrupt the player.
struct CheckPlaybackIntent: AppIntent {
    static var title: LocalizedStringResource = "Check playback and connectivity"
    static var description = IntentDescription("Returns system for online playback and record for microphone capture.")
    static var openAppWhenRun = false

    static func route(playing: Bool, online: Bool) -> String {
        playing && online ? "system" : "record"
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        #if os(macOS)
        let playing = Self.hasActiveOutput()
        #else
        let audio = AVAudioSession.sharedInstance()
        let playing = audio.isOtherAudioPlaying || audio.secondaryAudioShouldBeSilencedHint
        #endif
        // The app's cached connectivity defaults to online at cold launch.
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        var paths = monitor.makeAsyncIterator()
        let online = await paths.next()?.status == .satisfied
        try Task.checkCancellation()
        let route = Self.route(playing: playing, online: online)
        let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "cochlea", category: "recognition")
        log.notice("Capture route: playback=\(playing, privacy: .public) online=\(online, privacy: .public) route=\(route, privacy: .public)")
        return .result(value: route)
    }
}

#if os(macOS)
extension CheckPlaybackIntent {
    // Read output activity only. A microphone session alone should never select Shazam.
    static func hasActiveOutput() -> Bool {
        guard #available(macOS 14.2, *) else { return false }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var list = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &bytes) == noErr, bytes > 0 else { return false }
        var processes = [AudioObjectID](repeating: 0, count: Int(bytes) / MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyData(system, &list, 0, nil, &bytes, &processes) == noErr else { return false }
        var output = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningOutput,
                                                mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
        return processes.contains { process in
            var active: UInt32 = 0
            var size = UInt32(MemoryLayout.size(ofValue: active))
            return AudioObjectGetPropertyData(process, &output, 0, nil, &size, &active) == noErr && active != 0
        }
    }
}
#endif

struct SaveShazamMatchIntent: AppIntent {
    static var title: LocalizedStringResource = "Save Shazam match"
    static var description = IntentDescription("Save a song identified by Recognize Music and queue it for Music Sync.")
    static var openAppWhenRun = false

    @Parameter(title: "Song title") var songTitle: String
    @Parameter(title: "Artist") var artist: String
    @Parameter(title: "Apple Music ID") var appleMusicID: String?
    @Parameter(title: "Shazam URL") var shazamURL: String?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let match = MatchMetadata(title: songTitle, artist: artist,
                                  appleMusicID: appleMusicID?.isEmpty == false ? appleMusicID : nil,
                                  shazamURL: shazamURL?.isEmpty == false ? shazamURL : nil)
        _ = try await Runtime.controller.get().importMatch(match)
        return .result(value: "\(songTitle) by \(artist)")
    }
}
