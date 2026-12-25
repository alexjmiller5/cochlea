import Foundation

@MainActor
final class DeliveryService: NSObject, URLSessionDataDelegate {
    /// A background upload the service never answers is otherwise resent by iOS for
    /// days while the app can only show it as sending; after this it fails and the
    /// queue's own Retry-After and backoff decide the next attempt.
    static let uploadTimeout: TimeInterval = 300
    let store: CaptureStore
    let uploadDirectory: URL
    let connection: () throws -> DeliveryConfiguration?
    let sessionConfiguration: URLSessionConfiguration
    let retryDelay: TimeInterval
    private let existingTasks: (() async -> [URLSessionTask])?
    var onChange: (() -> Void)?
    var onRecordsChanged: (() async -> Void)?
    var backgroundCompletion: (() -> Void)?
    private(set) var connectionIssue: String?
    private(set) var uploadingIDs: Set<UUID> = []
    private var responses: [Int: Data] = [:]
    private var completionWork: Task<Void, Never>?
    private var currentConfiguration: DeliveryConfiguration?
    private var enqueuing = false
    private var enqueueAgain = false
    private var changingConnection = false
    private var supersededTaskIDs: Set<Int> = []
    private var retryTask: Task<Void, Never>?
    private var invalidated = false
    private var checkingConnection = false
    private var nextConnectionCheck = Date.distantPast
    private(set) var connectionVerified = false
    lazy var session = URLSession(configuration: sessionConfiguration, delegate: self, delegateQueue: .main)

    init(store: CaptureStore, uploadDirectory: URL, connection: @escaping () throws -> DeliveryConfiguration?,
         sessionConfiguration: URLSessionConfiguration, retryDelay: TimeInterval = 30,
         existingTasks: (() async -> [URLSessionTask])? = nil) {
        self.store = store
        self.uploadDirectory = uploadDirectory
        self.connection = connection
        sessionConfiguration.timeoutIntervalForResource = Self.uploadTimeout
        self.sessionConfiguration = sessionConfiguration
        self.retryDelay = max(0.01, retryDelay)
        self.existingTasks = existingTasks
        super.init()
        do {
            currentConfiguration = try connection()
            if currentConfiguration == nil { connectionIssue = "Connect Music Sync in Settings to add songs to Spotify." }
            else if try store.records().contains(where: { $0.awaitsSpotify && $0.deliveryBlocked }) {
                connectionIssue = ConnectionCheckError.rejected.localizedDescription
            }
        } catch { connectionIssue = error.localizedDescription }
    }

    func enqueue() async throws {
        guard !invalidated, !changingConnection else { return }
        guard !enqueuing else { enqueueAgain = true; return }
        enqueuing = true
        retryTask?.cancel()
        retryTask = nil
        defer {
            enqueuing = false
            onChange?()
            if enqueueAgain {
                enqueueAgain = false
                Task { try? await enqueue() }
            }
        }
        do {
            let tasks = await currentTasks()
            guard !invalidated, !changingConnection else { return }
            let configuration = try connection()
            currentConfiguration = configuration
            guard let configuration else {
                connectionIssue = "Connect Music Sync in Settings to add songs to Spotify."
                return
            }
            let all = try store.records()
            let records = all.filter { $0.state == .matched }
            // Given-up captures are asked about too: a version picked later still arrives.
            let accepted = all.filter { ($0.state == .accepted || $0.state == .notAdded) && !$0.deliveryBlocked }
            let started = Dictionary(records.map { ($0.id, $0.deliveryStartedAt) }, uniquingKeysWith: { first, _ in first })
            // URLSession may omit a finished transfer before its completion
            // callback persists the receipt. Keep our IDs until that callback;
            // adopt restored tasks only for the active connection, and replace
            // ones older than the upload timeout (earlier builds had none).
            for task in tasks where task.state != .completed && !supersededTaskIDs.contains(task.taskIdentifier) &&
                    task.originalRequest?.url == configuration.endpoint &&
                    task.originalRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer " + configuration.token {
                guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)) else { continue }
                if uploadingIDs.contains(id) { continue }
                if let begun = started[id] ?? nil, Date().timeIntervalSince(begun) < Self.uploadTimeout + 60 {
                    uploadingIDs.insert(id)
                } else {
                    supersededTaskIDs.insert(task.taskIdentifier)
                    task.cancel()
                }
            }
            guard !all.contains(where: { $0.awaitsSpotify && $0.deliveryBlocked }) else {
                connectionIssue = ConnectionCheckError.rejected.localizedDescription
                return
            }
            connectionIssue = nil
            try FileManager.default.createDirectory(at: uploadDirectory, withIntermediateDirectories: true)
            for record in records {
                guard !uploadingIDs.contains(record.id),
                      record.nextAttemptAt.map({ $0 <= Date() }) ?? true,
                      let metadata = record.metadata else { continue }
                let file = uploadFile(record.id)
                try CapturePayload(id: record.id, metadata: metadata, heardAt: record.heardAt).data().write(
                    to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                var request = URLRequest(url: configuration.endpoint)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer " + configuration.token, forHTTPHeaderField: "Authorization")
                try store.deliveryStarted(record)
                let task = session.uploadTask(with: request, fromFile: file)
                task.taskDescription = record.id.uuidString
                uploadingIDs.insert(record.id)
                task.resume()
            }
            let due = accepted.filter {
                let next = $0.nextAttemptAt ?? .distantPast
                // A given-up capture waiting longer than this build ever asks for was
                // stamped by 0.10.0's day-long recheck: ask now. So is a wait past this
                // app's longest backoff: Music Sync's own next search, which a pick can beat.
                return next <= Date() ||
                    next > Date().addingTimeInterval($0.state == .notAdded ? CaptureStore.givenUpRecheck : 3600)
            }
            // Rows added before Music Sync named replacements, a batch per use.
            let unnamed = Array(all.filter(\.awaitsReplacementCheck).prefix(Self.statusBatch - min(due.count, Self.statusBatch)))
            if await checkStatuses(due + unnamed, configuration) {
                await onRecordsChanged?()
            }
            let next = (records.filter { !uploadingIDs.contains($0.id) && $0.metadata != nil } +
                        accepted.filter { $0.state == .accepted && !$0.deliveryBlocked })
                .compactMap(\.nextAttemptAt).min()
            if let next { scheduleRetry(at: next) }
        } catch {
            connectionIssue = error.localizedDescription
            scheduleRetry(at: Date().addingTimeInterval(retryDelay))
            throw error
        }
    }

    // Recheck a durable auth pause on explicit app/Shortcut use. A stale failure
    // must not indefinitely block a now-valid connection and all newer songs.
    func recoverConnection() async {
        guard !checkingConnection, !changingConnection, Date() >= nextConnectionCheck,
              (try? store.records().contains(where: { $0.awaitsSpotify && $0.deliveryBlocked })) == true else { return }
        _ = await verifyConnection()
    }

    @discardableResult
    func verifyConnection() async -> Bool {
        guard !checkingConnection else { return connectionVerified }
        checkingConnection = true
        nextConnectionCheck = Date().addingTimeInterval(60)
        defer { checkingConnection = false; onChange?() }
        do {
            guard let configuration = try connection() else {
                connectionIssue = "Connect Music Sync in Settings to add songs to Spotify."
                connectionVerified = false
                return false
            }
            let checkConfiguration = URLSessionConfiguration.ephemeral
            checkConfiguration.protocolClasses = sessionConfiguration.protocolClasses
            try await ConnectionVerifier().verify(configuration, sessionConfiguration: checkConfiguration)
            // A settings save may replace credentials while the check is in flight.
            guard let latest = try connection(), latest.endpoint == configuration.endpoint,
                  latest.token == configuration.token else { return false }
            connectionVerified = true
            connectionIssue = nil
            if try store.records().contains(where: { $0.awaitsSpotify && $0.deliveryBlocked }) {
                try await connectionChanged()
            }
            return true
        } catch {
            connectionVerified = false
            connectionIssue = error.localizedDescription
            return false
        }
    }

    func connectionChanged() async throws {
        changingConnection = true
        nextConnectionCheck = .distantPast
        currentConfiguration = nil
        retryTask?.cancel()
        retryTask = nil
        for task in await currentTasks() {
            supersededTaskIDs.insert(task.taskIdentifier)
            task.cancel()
        }
        uploadingIDs.removeAll()
        defer { changingConnection = false; onChange?() }
        for record in try store.records() where record.awaitsSpotify {
            record.nextAttemptAt = nil
            record.deliveryBlocked = false
            record.lastError = nil
        }
        try store.save()
        changingConnection = false
        try await enqueue()
    }

    /// Asks Music Sync what became of accepted captures; true when any changed.
    static let statusBatch = 60

    private func checkStatuses(_ records: [CaptureRecord], _ configuration: DeliveryConfiguration) async -> Bool {
        guard !records.isEmpty else { return false }
        // Its own short-lived session: the background session's delegate tracks uploads by task ID.
        let checkConfiguration = URLSessionConfiguration.ephemeral
        checkConfiguration.protocolClasses = sessionConfiguration.protocolClasses
        checkConfiguration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: checkConfiguration)
        defer { session.finishTasksAndInvalidate() }
        for record in records.prefix(Self.statusBatch) {
            var request = URLRequest(url: configuration.endpoint.appendingPathComponent(record.id.uuidString.lowercased()))
            request.setValue("Bearer " + configuration.token, forHTTPHeaderField: "Authorization")
            var status = 0
            var data = Data()
            if let (body, response) = try? await session.data(for: request, delegate: RefuseRedirects()) {
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
                data = body
            }
            guard !invalidated, !changingConnection,
                  record.state == .accepted || record.state == .notAdded || record.awaitsReplacementCheck else { continue }
            try? store.statusChecked(record, status: status, data: data, retryDelay: retryDelay)
        }
        return true
    }

    private func scheduleRetry(at date: Date) {
        retryTask?.cancel()
        guard !invalidated else { return }
        // A suspended app resumes this deadline when iOS lets it execute again.
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(min(86400, max(0, date.timeIntervalSinceNow)))) }
            catch { return }
            guard let self else { return }
            self.retryTask = nil
            try? await self.enqueue()
        }
    }

    private func currentTasks() async -> [URLSessionTask] {
        if let existingTasks { return await existingTasks() }
        return await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
    }

    private func uploadFile(_ id: UUID) -> URL {
        uploadDirectory.appendingPathComponent(id.uuidString + ".json")
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        MainActor.assumeIsolated {
            var body = responses[dataTask.taskIdentifier] ?? Data()
            guard body.count + data.count <= 64 * 1024 else {
                dataTask.cancel()
                return
            }
            body.append(data)
            responses[dataTask.taskIdentifier] = body
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated {
            let body = responses.removeValue(forKey: task.taskIdentifier) ?? Data()
            guard supersededTaskIDs.remove(task.taskIdentifier) == nil,
                  let configuration = currentConfiguration,
                  task.originalRequest?.url == configuration.endpoint,
                  task.originalRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer " + configuration.token else { return }
            guard let description = task.taskDescription, let id = UUID(uuidString: description) else { return }
            uploadingIDs.remove(id)
            defer { onChange?() }
            do {
                if let record = try store.records().first(where: { $0.id == id }) {
                    let response = task.response as? HTTPURLResponse
                    try store.deliveryFinished(record, status: error == nil ? response?.statusCode ?? 0 : 0,
                                               data: body, retryAfter: response?.value(forHTTPHeaderField: "Retry-After"),
                                               retryDelay: retryDelay)
                }
                try? FileManager.default.removeItem(at: uploadFile(id))
                let previous = completionWork
                completionWork = Task {
                    await previous?.value
                    await onRecordsChanged?()
                    try? await enqueue()
                }
            } catch {
                connectionIssue = "Could not update delivery. Your song is saved for another attempt."
                scheduleRetry(at: Date().addingTimeInterval(retryDelay))
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        MainActor.assumeIsolated {
            invalidated = true
            retryTask?.cancel()
            retryTask = nil
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                               willPerformHTTPRedirection response: HTTPURLResponse,
                               newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            let completion = backgroundCompletion
            backgroundCompletion = nil
            Task {
                await completionWork?.value
                completion?()
            }
        }
    }
}

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
