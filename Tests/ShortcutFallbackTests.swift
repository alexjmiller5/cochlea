#if os(iOS)
import XCTest
import ShazamKit
@testable import Cochlea

@MainActor
final class ShortcutFallbackTests: XCTestCase {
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
}
#endif
