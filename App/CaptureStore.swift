import Foundation
import ShazamKit
import SwiftData

enum CaptureState: String, Codable {
    // accepted: Music Sync stored the capture and adds it to Spotify from its own queue.
    case pending, matched, accepted, delivered, unmatched, notAdded = "not_added"
}

enum SpotifyOutcome: String {
    case added, notAdded = "not_added", unknown
}

/// Why the last delivery attempt did not confirm the song, as the capture list shows it.
enum DeliveryStatus: String {
    case spotifyBusy = "spotify_busy", notOnSpotify = "not_on_spotify", retrying
}

@Model
final class CaptureRecord {
    @Attribute(.unique) var id: UUID
    var createdAt: Date
    /// When the music was heard: the start of a live capture's recording. Nil for an
    /// imported clip and for captures saved before Cochlea sent it; Music Sync then
    /// estimates, and an already-sent capture keeps the payload it was first sent with.
    var heardAt: Date?
    var stateValue: String
    var title: String?
    var artist: String?
    var appleMusicID: String?
    var shazamURL: String?
    var appleMusicURL: String?
    var isrc: String?
    var lastError: String?
    var nextAttemptAt: Date?
    var lastAttemptAt: Date?
    var deliveryBlocked: Bool = false
    var notificationEligible: Bool = false
    var recognitionNotificationDate: Date?
    var deliveryNotificationScheduled: Bool = false
    var spotifyOutcomeValue: String?
    var spotifyFailureNotificationDate: Date?
    var deliveryStatusValue: String?
    var failedDeliveries: Int = 0
    var deliveryStartedAt: Date?
    /// The Soma task Music Sync filed for reconciling a capture Spotify has no exact match for.
    var reconcileTaskID: String?
    /// The version Music Sync added in place of a recording Spotify does not have.
    var replacementTitle: String?
    var replacementArtist: String?
    /// False on rows added before Music Sync named replacements: they are asked about once more.
    var replacementChecked: Bool = false

    var awaitsReplacementCheck: Bool { state == .delivered && !replacementChecked }

    var deliveryStatus: DeliveryStatus? {
        get { deliveryStatusValue.flatMap(DeliveryStatus.init(rawValue:)) }
        set { deliveryStatusValue = newValue?.rawValue }
    }

    var spotifyOutcome: SpotifyOutcome? {
        get { spotifyOutcomeValue.flatMap(SpotifyOutcome.init(rawValue:)) }
        set { spotifyOutcomeValue = newValue?.rawValue }
    }

    var state: CaptureState {
        get { CaptureState(rawValue: stateValue) ?? .pending }
        set { stateValue = newValue.rawValue }
    }

    init(id: UUID = UUID()) {
        self.id = id
        createdAt = Date()
        stateValue = CaptureState.pending.rawValue
    }

    /// Identified, but not yet confirmed on Spotify.
    var awaitsSpotify: Bool { state == .matched || state == .accepted }

    var metadata: MatchMetadata? {
        guard let title, let artist else { return nil }
        return MatchMetadata(title: title, artist: artist, appleMusicID: appleMusicID, shazamURL: shazamURL, appleMusicURL: appleMusicURL, isrc: isrc)
    }
}

@MainActor
final class CaptureStore {
    let container: ModelContainer
    let context: ModelContext
    let signatureDirectory: URL
    let recordingDirectory: URL

    static func applicationDirectory(in root: URL) throws -> URL {
        let destination = root.appendingPathComponent("cochlea", isDirectory: true)
        let previous = root.appendingPathComponent("offline-shazam", isDirectory: true)
        let files = FileManager.default
        if files.fileExists(atPath: previous.path) {
            // An atomic move preserves the queue, SQLite sidecars, signatures and uploads.
            // Refuse a collision instead of silently hiding or overwriting either queue.
            try files.moveItem(at: previous, to: destination)
        }
        return destination
    }

    init(directory: URL) throws {
        signatureDirectory = directory.appendingPathComponent("signatures", isDirectory: true)
        recordingDirectory = directory.appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: signatureDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: recordingDirectory, withIntermediateDirectories: true)
        container = try ModelContainer(for: CaptureRecord.self, configurations: ModelConfiguration(url: directory.appendingPathComponent("queue.sqlite")))
        context = ModelContext(container)
        context.autosaveEnabled = false
    }

    func records() throws -> [CaptureRecord] {
        try context.fetch(FetchDescriptor<CaptureRecord>(sortBy: [SortDescriptor(\.createdAt)]))
    }

    private func signatureURL(_ record: CaptureRecord) -> URL {
        signatureDirectory.appendingPathComponent(record.id.uuidString + ".shazamsignature")
    }

    /// Saves a capture; a `recording` file is moved into the store and kept for export.
    func capture(signature: SHSignature, recording: URL? = nil, heardAt: Date? = nil) throws -> CaptureRecord {
        let record = CaptureRecord()
        record.heardAt = heardAt
        let url = signatureURL(record)
        try signature.dataRepresentation.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        context.insert(record)
        do {
            try context.save()
        } catch {
            context.rollback()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        if let recording {
            let destination = recordingDirectory.appendingPathComponent(record.id.uuidString)
                .appendingPathExtension(recording.pathExtension.isEmpty ? "m4a" : recording.pathExtension)
            // The capture is already durable; a recording that cannot be kept is dropped, not fatal.
            if (try? FileManager.default.moveItem(at: recording, to: destination)) == nil {
                try? FileManager.default.removeItem(at: recording)
            }
        }
        return record
    }

    /// Captures that kept a recording, from one directory listing.
    func recordedIDs() throws -> Set<UUID> {
        let files = try FileManager.default.contentsOfDirectory(at: recordingDirectory, includingPropertiesForKeys: nil)
        return Set(files.compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) })
    }

    func recording(for record: CaptureRecord) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: recordingDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.first { $0.deletingPathExtension().lastPathComponent == record.id.uuidString }
    }

    func signature(for record: CaptureRecord) throws -> Data {
        try Data(contentsOf: signatureURL(record))
    }

    func replaceSignature(of record: CaptureRecord, with data: Data) throws {
        try data.write(to: signatureURL(record), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func save() throws {
        do { try context.save() }
        catch { context.rollback(); throw error }
    }

    func importMatch(_ metadata: MatchMetadata, heardAt: Date? = nil) throws -> CaptureRecord {
        let record = CaptureRecord()
        record.heardAt = heardAt ?? record.createdAt
        try matched(record, metadata: metadata)
        return record
    }

    func matched(_ record: CaptureRecord, metadata: MatchMetadata) throws {
        guard !metadata.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !metadata.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CocoaError(.coderInvalidValue)
        }
        if record.modelContext == nil { context.insert(record) }
        record.title = metadata.title
        record.artist = metadata.artist
        record.appleMusicID = metadata.appleMusicID
        record.shazamURL = metadata.shazamURL
        record.appleMusicURL = metadata.appleMusicURL
        record.isrc = metadata.isrc?.replacingOccurrences(of: "-", with: "").uppercased()
        record.state = .matched
        record.notificationEligible = true
        record.lastError = nil
        record.nextAttemptAt = nil
        record.deliveryBlocked = false
        try save()
    }

    func deliveryStarted(_ record: CaptureRecord) throws {
        // A new request may reach Spotify. A previous pre-mutation failure no
        // longer proves the current outcome, even if this process is terminated.
        if record.spotifyOutcome == .notAdded { record.spotifyOutcome = nil }
        record.deliveryStartedAt = Date()
        try save()
    }

    /// Seconds a numeric or HTTP-date Retry-After asks for; nil when absent or unusable.
    private static func retryAfterDelay(_ value: String?, now: Date) -> TimeInterval? {
        guard let value else { return nil }
        if let seconds = Double(value) { return seconds.isFinite && seconds >= 0 ? seconds : nil }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return format.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }

    func deliveryFinished(_ record: CaptureRecord, status: Int, data: Data, retryAfter: String? = nil,
                          now: Date = Date(), retryDelay: TimeInterval = 30) throws {
        guard record.state == .matched else { return }
        struct Receipt: Decodable {
            let ok: Bool
            let capture_id: UUID?
            let isrc: String?
            let reason: String?
            let status: String?
            let task_id: String?
        }
        let receipt = try? JSONDecoder().decode(Receipt.self, from: data)
        let trustedReceipt = ((200..<300).contains(status) || (400..<600).contains(status)) &&
            status != 401 && status != 403 && receipt?.capture_id == record.id
        let outcome = trustedReceipt ? Self.spotifyOutcome(from: data) : nil
        // Explicit unknown means the service crossed its durable attempt marker.
        // Neither that fact nor an acknowledged addition can later be downgraded.
        if record.spotifyOutcome != .added {
            if outcome == .added {
                record.spotifyOutcome = .added
            } else if record.spotifyOutcome != .unknown {
                record.spotifyOutcome = outcome == .notAdded && receipt?.ok != false ? nil : outcome
            }
        }
        if (200..<300).contains(status), receipt?.ok == true,
           receipt?.capture_id == record.id, let isrc = receipt?.isrc,
           Self.confirms(isrc, record, alternateAdded: receipt?.status == "added" && outcome == .added) {
            markDelivered(record, data: data)
        } else if status == 202, receipt?.ok == true, receipt?.capture_id == record.id, receipt?.status == "queued" {
            // Stored by Music Sync: the upload is done and its own queue reaches Spotify.
            record.state = .accepted
            record.lastError = nil
            record.deliveryBlocked = false
            record.deliveryStatus = nil
            record.failedDeliveries = 0
            record.deliveryStartedAt = nil
            let firstCheck = max(retryDelay / 2, Self.retryAfterDelay(retryAfter, now: now) ?? 0)
            record.nextAttemptAt = now.addingTimeInterval(firstCheck)
        } else {
            record.deliveryBlocked = status == 401 || status == 403
            record.deliveryStartedAt = nil
            let serverDelay = Self.retryAfterDelay(retryAfter, now: now)
            if record.deliveryBlocked {
                record.deliveryStatus = nil
                record.lastError = "Connection needs attention in Settings."
                record.nextAttemptAt = nil
            } else if trustedReceipt, receipt?.reason == "no_match" {
                // Definitive until Spotify's catalog changes: check once a day.
                record.deliveryStatus = .notOnSpotify
                record.reconcileTaskID = receipt?.task_id
                record.lastError = "Spotify has no exact match for this recording yet."
                record.nextAttemptAt = now.addingTimeInterval(max(86400, serverDelay ?? 0))
            } else if status == 503 || status == 429, let serverDelay {
                record.deliveryStatus = .spotifyBusy
                record.lastError = "Spotify is limiting requests from Music Sync."
                record.nextAttemptAt = now.addingTimeInterval(max(retryDelay, serverDelay))
            } else {
                // Without a server deadline, back off exponentially up to an hour.
                let backoff = min(3600, retryDelay * pow(2, Double(min(record.failedDeliveries, 16))))
                record.deliveryStatus = .retrying
                record.lastError = "Delivery not confirmed. Saved for another attempt."
                record.nextAttemptAt = now.addingTimeInterval(max(backoff, serverDelay ?? 0))
            }
            record.failedDeliveries += 1
        }
        try save()
        if record.state == .delivered {
            try? FileManager.default.removeItem(at: signatureURL(record))
        }
    }

    private static func isoDate(_ value: String) -> Date? {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    private static func spotifyOutcome(from data: Data) -> SpotifyOutcome? {
        struct OutcomeReceipt: Decodable {
            let spotify_outcome: String?
        }
        // Decode separately so malformed optional data cannot invalidate a legacy acknowledgement.
        let outcome = try? JSONDecoder().decode(OutcomeReceipt.self, from: data).spotify_outcome
        return outcome.flatMap(SpotifyOutcome.init(rawValue:))
    }

    private static func confirms(_ isrc: String, _ record: CaptureRecord, alternateAdded: Bool) -> Bool {
        guard !isrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let normalized = isrc.replacingOccurrences(of: "-", with: "").uppercased()
        if record.isrc == nil || record.isrc == normalized { return true }
        // A final receipt for this capture can confirm a Music Sync resolution with a different recording ID.
        return alternateAdded && normalized.wholeMatch(of: #/[A-Z]{2}[A-Z0-9]{3}[0-9]{7}/#) != nil
    }

    private func markDelivered(_ record: CaptureRecord, data: Data) {
        struct Receipt: Decodable {
            struct Replacement: Decodable { let title: String?; let artist: String? }
            let replacement: Replacement?
        }
        // Decoded on its own: a malformed optional field cannot undo a confirmed addition.
        if let replacement = (try? JSONDecoder().decode(Receipt.self, from: data))?.replacement,
           let title = replacement.title, !title.isEmpty {
            record.replacementTitle = title
            record.replacementArtist = replacement.artist
        }
        record.state = .delivered
        record.replacementChecked = true
        record.spotifyOutcome = .added
        record.lastError = nil
        record.nextAttemptAt = nil
        record.deliveryBlocked = false
        record.deliveryStatus = nil
        record.failedDeliveries = 0
        record.deliveryStartedAt = nil
    }

    /// The least time between status checks of a given-up capture; they ride along with
    /// other delivery work (opening the app, a new capture) and never set a timer.
    static let givenUpRecheck: TimeInterval = 60

    /// Music Sync's answer to `GET <endpoint>/<capture_id>` for an accepted capture.
    func statusChecked(_ record: CaptureRecord, status: Int, data: Data, now: Date = Date(),
                       retryDelay: TimeInterval = 30) throws {
        guard record.state == .accepted || record.state == .notAdded || record.awaitsReplacementCheck else { return }
        struct View: Decodable {
            let capture_id: UUID?
            let status: String?
            let isrc: String?
            let retry_at: String?
            let reason: String?
            let task_id: String?
        }
        let view = status == 200 ? try? JSONDecoder().decode(View.self, from: data) : nil
        let serverRetry = view?.retry_at.flatMap(Self.isoDate)
        func checkLater() {
            let backoff = min(3600, retryDelay * pow(2, Double(min(record.failedDeliveries, 16))))
            record.nextAttemptAt = max(now.addingTimeInterval(backoff), serverRetry ?? .distantPast)
            record.failedDeliveries += 1
        }
        // Music Sync's `added` is final even while its own catalog work, and so the ISRC, is pending.
        let added = view?.capture_id == record.id && view?.status == "added" &&
            (view?.isrc.map { Self.confirms($0, record, alternateAdded: Self.spotifyOutcome(from: data) == .added) }
                ?? (Self.spotifyOutcome(from: data) == .added))
        if record.state == .delivered {
            if view?.capture_id == record.id && view?.status == "added" { markDelivered(record, data: data) }
        } else if record.state == .notAdded {
            // Given up on, but a version picked later still arrives: ask again on later use.
            if added { markDelivered(record, data: data) } else { record.nextAttemptAt = now.addingTimeInterval(Self.givenUpRecheck) }
        } else if status == 404 {
            // Music Sync does not know it: send it again (the capture ID makes that safe).
            record.state = .matched
            record.nextAttemptAt = nil
            record.deliveryStatus = nil
            record.failedDeliveries = 0
            record.lastError = nil
        } else if status == 401 || status == 403 || (view?.capture_id == record.id && view?.status == "rejected") {
            record.deliveryBlocked = true
            record.nextAttemptAt = nil
            record.lastError = "Connection needs attention in Settings."
        } else if added {
            markDelivered(record, data: data)
        } else if let view, view.capture_id == record.id, view.status == "not_added",
                  view.reason == "unavailable", view.retry_at == nil,
                  record.spotifyOutcome != .added, record.spotifyOutcome != .unknown {
            record.state = .notAdded
            record.spotifyOutcome = .notAdded
            record.deliveryStatus = nil
            record.reconcileTaskID = view.task_id
            record.nextAttemptAt = now.addingTimeInterval(Self.givenUpRecheck)
            record.failedDeliveries = 0
            record.deliveryBlocked = false
            record.deliveryStartedAt = nil
            record.lastError = "Music Sync could not add this song to Spotify."
        } else if let view, view.capture_id == record.id, view.status == "not_added", view.reason == "no_match" {
            let next = serverRetry ?? now.addingTimeInterval(86400)
            record.deliveryStatus = .notOnSpotify
            record.reconcileTaskID = view.task_id
            record.spotifyOutcome = .notAdded
            record.failedDeliveries = 0
            record.nextAttemptAt = max(next, now.addingTimeInterval(retryDelay))
            record.lastError = "Music Sync checks Spotify again " + CaptureRecord.retryTime(next, now: now) + "."
        } else {
            if view?.capture_id == record.id { record.deliveryStatus = nil }
            checkLater()
        }
        try save()
        if record.state == .delivered {
            try? FileManager.default.removeItem(at: signatureURL(record))
        }
    }
}

extension CaptureRecord {
    /// The capture list's status for this capture: what delivery is actually doing, never an open-ended spinner.
    func deliveryLabel(isUploading: Bool, isOnline: Bool, connectionIssue: String?, now: Date = Date()) -> String {
        switch state {
        case .pending: return "Saved for identification"
        case .delivered: return replacementTitle == nil ? "Added to Spotify" : "Replacement added to Spotify"
        case .unmatched: return "Not identified"
        case .notAdded: return "Not available on Spotify"
        case .accepted:
            if deliveryBlocked || connectionIssue != nil { return "Needs reconnect" }
            return deliveryStatus == .notOnSpotify ? notOnSpotifyLabel : "Saved to Music Sync"
        case .matched:
            if !isOnline { return "Waiting for internet" }
            if deliveryBlocked || connectionIssue != nil { return "Needs reconnect" }
            if isUploading { return "Sending to Spotify…" }
            guard let next = nextAttemptAt else { return "Queued for Spotify" }
            switch deliveryStatus {
            case .notOnSpotify: return notOnSpotifyLabel
            case .spotifyBusy: return "Spotify busy, retrying at " + Self.retryTime(next, now: now)
            case .retrying, nil: return "Retrying at " + Self.retryTime(next, now: now)
            }
        }
    }

    private var notOnSpotifyLabel: String {
        reconcileTaskID == nil ? "Not on Spotify (no exact match)" : "Not on Spotify, task created for you"
    }

    static func retryTime(_ date: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}
