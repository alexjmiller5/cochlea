import XCTest
import ShazamKit
@testable import Cochlea

@MainActor
final class ShortcutFallbackTests: XCTestCase {
    func testSystemRecognitionRequiresBothPlaybackAndConnectivity() async throws {
        XCTAssertEqual(CheckPlaybackIntent.route(playing: true, online: true), "system")
        XCTAssertEqual(CheckPlaybackIntent.route(playing: false, online: true), "record")
        XCTAssertEqual(CheckPlaybackIntent.route(playing: true, online: false), "record")
        XCTAssertEqual(CheckPlaybackIntent.route(playing: false, online: false), "record")
    }

    func testRefusedStartReturnsTheRetrySignalOnlyWhenAsked() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try CaptureStore(directory: directory)
        let service = DeliveryService(store: store, uploadDirectory: directory.appendingPathComponent("uploads"),
            connection: { nil }, sessionConfiguration: .ephemeral)
        defer { service.session.finishTasksAndInvalidate() }
        var active = false
        let activity = RecordingActivity(resultDuration: .zero) { _, _ in
            active = true
            return .init(update: { _ in }, end: { active = false })
        }
        let refusal = NSError(domain: NSOSStatusErrorDomain, code: 560557684)
        var failure: Error = refusal
        let controller = CaptureController(store: store, delivery: service, recordAudio: {
            try await AudioRecorder.refusable { throw failure }
        }, recognize: { _ in nil }, recordingActivity: activity)
        let action = CaptureSongIntent()
        action.recordAudioOnly = true
        do { _ = try await action.captureValue(controller); XCTFail() }
        catch let refused as StartRefused { XCTAssertEqual(refused.localizedDescription, refusal.localizedDescription) }
        action.returnRetrySignal = true
        let signal = try await action.captureValue(controller)
        XCTAssertEqual(signal, "COCHLEA_RETRY")
        XCTAssertFalse(active)
        for decision in [CaptureError.microphoneDenied, PlaybackStartFailure()] as [Error] {
            failure = decision
            do { _ = try await action.captureValue(controller); XCTFail() }
            catch { XCTAssertFalse(error is StartRefused) }
        }
        XCTAssertTrue(try store.records().isEmpty)
    }

    #if os(macOS)
    func testMacExportsSyncedCaptureActions() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "extract", withExtension: "actionsdata", subdirectory: "Metadata.appintents"))
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let actions = try XCTUnwrap(metadata["actions"] as? [String: [String: Any]])
        for name in ["CheckPlaybackIntent", "SaveShazamMatchIntent", "CaptureSongIntent"] {
            XCTAssertEqual(actions[name]?["openAppWhenRun"] as? Bool, false, name)
        }
        let parameters = try XCTUnwrap(actions["CaptureSongIntent"]?["parameters"] as? [[String: Any]])
        XCTAssertTrue(parameters.contains { $0["name"] as? String == "recordAudioOnly" })
    }
    #else
    func testStandalonePlaybackUsesManagedSessionInsideActivity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try CaptureStore(directory: directory)
        let service = DeliveryService(store: store, uploadDirectory: directory.appendingPathComponent("uploads"),
            connection: { nil }, sessionConfiguration: .ephemeral)
        defer { service.session.finishTasksAndInvalidate() }
        var active = false
        var updates = 0
        let activity = RecordingActivity(resultDuration: .zero) { _, _ in
            active = true
            return .init(update: { outcome in
                XCTAssertEqual(outcome, .recognized(title: "Song", artist: "Artist"))
                updates += 1
            }, end: { active = false })
        }
        var calls = 0
        let controller = CaptureController(store: store, delivery: service, recordAudio: {
            throw PlaybackStartFailure()
        }, recognize: { _ in XCTFail("Already matched"); return nil }, recordingActivity: activity)
        controller.otherAudioPlaying = { true }
        controller.managedMatch = {
            XCTAssertTrue(active)
            calls += 1
            return MatchMetadata(title: "Song", artist: "Artist")
        }
        let action = CaptureSongIntent()
        let result = try await action.captureValue(controller)
        XCTAssertEqual(result, "Song by Artist")
        XCTAssertFalse(active)
        XCTAssertEqual(updates, 1)
        let row = try XCTUnwrap(store.records().first)
        XCTAssertEqual(row.state, .matched)
        XCTAssertNil(store.recording(for: row))
        XCTAssertThrowsError(try store.signature(for: row))
        action.recordAudioOnly = true
        do { _ = try await action.captureValue(controller); XCTFail("Expected normal recorder") }
        catch is PlaybackStartFailure {}
        XCTAssertEqual(calls, 1)
        action.recordAudioOnly = false
        action.allowShazamFallback = true
        let signal = try await action.captureValue(controller)
        XCTAssertEqual(signal, "COCHLEA_USE_SHAZAM")
        action.allowShazamFallback = false
        controller.otherAudioPlaying = { false }
        do { _ = try await action.captureValue(controller); XCTFail() } catch is PlaybackStartFailure {}
        controller.otherAudioPlaying = { true }
        do { _ = try await controller.capture(); XCTFail() } catch is PlaybackStartFailure {}
        XCTAssertEqual(calls, 1)
        controller.managedMatch = { throw CaptureError.microphoneDenied }
        do { _ = try await action.captureValue(controller); XCTFail() } catch CaptureError.microphoneDenied {}
        XCTAssertFalse(active)
        controller.managedMatch = { [weak controller] in
            controller?.cancelCapture()
            return MatchMetadata(title: "Canceled", artist: "Artist")
        }
        let canceled = try await action.captureValue(controller)
        XCTAssertEqual(canceled, "Capture canceled")
        XCTAssertFalse(active)
        XCTAssertEqual(updates, 1)
        XCTAssertEqual(try store.records().count, 1)
    }

    func testRejectedEngineStartOnlyBranchesDuringPlayback() async throws {
        let refused = NSError(domain: "com.apple.coreaudio.avfaudio", code: 2003329396)
        XCTAssertThrowsError(try AudioRecorder.startEngine(otherAudio: true) { throw refused }) {
            XCTAssertTrue($0 is PlaybackStartFailure)
        }
        for (playing, error) in [(false, refused), (true, NSError(domain: "other", code: refused.code)),
                                 (true, NSError(domain: refused.domain, code: 1))] {
            XCTAssertThrowsError(try AudioRecorder.startEngine(otherAudio: playing) { throw error }) {
                XCTAssertEqual($0 as NSError, error)
            }
        }
        XCTAssertThrowsError(try AudioRecorder.startEngine(otherAudio: true) { throw CancellationError() }) {
            XCTAssertTrue($0 is CancellationError)
        }
        try AudioRecorder.startEngine(otherAudio: true) {}
    }

    func testShortcutFallbackSavesOneDurableMatchWithoutAudio() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try CaptureStore(directory: directory)
        let service = DeliveryService(store: store, uploadDirectory: directory.appendingPathComponent("uploads"),
            connection: { nil }, sessionConfiguration: .ephemeral)
        defer { service.session.finishTasksAndInvalidate() }
        var ended = 0
        let activity = RecordingActivity { _, _ in
            .init(update: { _ in XCTFail("No recording") }, end: { ended += 1 })
        }
        let controller = CaptureController(store: store, delivery: service, recordAudio: {
            throw PlaybackStartFailure()
        }, recognize: { _ in XCTFail("Already matched"); return nil }, recordingActivity: activity)
        let action = CaptureSongIntent()
        do { _ = try await action.captureValue(controller); XCTFail("Standalone action must report failure") }
        catch is PlaybackStartFailure {}
        action.allowShazamFallback = true
        let result = try await action.captureValue(controller)
        XCTAssertEqual(result, "COCHLEA_USE_SHAZAM")
        XCTAssertEqual(ended, 2)
        XCTAssertTrue(try store.records().isEmpty)
        let canceled = CaptureController(store: store, delivery: service, recordAudio: {
            throw CancellationError()
        }, recognize: { _ in nil }, recordingActivity: activity)
        let canceledResult = try await action.captureValue(canceled)
        XCTAssertEqual(canceledResult, "Capture canceled")
        XCTAssertTrue(try store.records().isEmpty)
        let match = MatchMetadata(title: "Track", artist: "Artist", appleMusicID: "123", shazamURL: "https://example.org/song")
        let saved = try await controller.importMatch(match)
        let reopened = try CaptureStore(directory: directory)
        let rows = try reopened.records()
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.id, saved.id)
        XCTAssertEqual(row.metadata, match)
        XCTAssertEqual(row.state, .matched)
        XCTAssertNotNil(row.heardAt)
        XCTAssertNil(reopened.recording(for: row))
        XCTAssertThrowsError(try reopened.signature(for: row))
        do { _ = try await controller.importMatch(.init(title: " ", artist: "Artist")); XCTFail("Empty title") }
        catch {}
        XCTAssertEqual(try store.records().count, 1)
    }
    #endif
}
