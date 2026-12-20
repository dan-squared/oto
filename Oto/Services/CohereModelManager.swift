//
//  CohereModelManager.swift
//  Oto
//
//  Resilient, byte-resumable downloader and lifecycle manager for the
//  FluidInference/cohere-transcribe-2.0-nano-coreml (q8) CoreML model bundle.
//
//  Design guarantees:
//  - Downloads ONLY the 11 files required for transcription (q8 encoder + fp16
//    4-layer GQA decoder + vocab.json — ~530 MB). Skips alignment heads and
//    .mlpackage sources.
//  - All writes go to a hidden `.staging-cohere-transcribe-2.0-nano/` directory
//    with `.part` suffixes and HTTP `Range` resumption.
//  - Network interruptions preserve partial bytes so the user can Resume right
//    where they left off (even across app restarts). Transient drops retry
//    automatically with short backoff before surfacing `.interrupted`.
//  - Cancel immediately stops the active stream and wipes the entire staging
//    directory — zero unfinished artifacts left behind.
//  - Atomic promotion: staging is moved into the final directory ONLY after
//    every file passes size verification and `vocab.json` parses cleanly.
//  - Never called from the shortcut/dictation path (explicit Settings action only).
//

import Foundation
import Synchronization
import os

nonisolated struct CohereModelFileSpec: Equatable, Sendable {
    let relativePath: String
    let expectedBytes: Int64
}

nonisolated enum CohereModelManifest {
    static let repoBaseURL = URL(
        string: "https://huggingface.co/FluidInference/cohere-transcribe-2.0-nano-coreml/resolve/main/q8/"
    )!
    static let modelDirectoryName = "cohere-transcribe-2.0-nano"
    static let stagingDirectoryName = ".staging-cohere-transcribe-2.0-nano"
    static let readyMarkerFilename = ".manifest-v1.ready"

    /// Exact `q8` transcription bundle from FluidInference/cohere-transcribe-2.0-nano-coreml.
    static let files: [CohereModelFileSpec] = [
        CohereModelFileSpec(relativePath: "cohere_encoder.mlmodelc/analytics/coremldata.bin", expectedBytes: 243),
        CohereModelFileSpec(relativePath: "cohere_encoder.mlmodelc/coremldata.bin", expectedBytes: 540),
        CohereModelFileSpec(relativePath: "cohere_encoder.mlmodelc/metadata.json", expectedBytes: 2_869),
        CohereModelFileSpec(relativePath: "cohere_encoder.mlmodelc/model.mil", expectedBytes: 1_301_280),
        CohereModelFileSpec(relativePath: "cohere_encoder.mlmodelc/weights/weight.bin", expectedBytes: 359_977_728),
        CohereModelFileSpec(relativePath: "cohere_decoder_cache_external_v3.mlmodelc/analytics/coremldata.bin", expectedBytes: 243),
        CohereModelFileSpec(relativePath: "cohere_decoder_cache_external_v3.mlmodelc/coremldata.bin", expectedBytes: 1_127),
        CohereModelFileSpec(relativePath: "cohere_decoder_cache_external_v3.mlmodelc/metadata.json", expectedBytes: 8_727),
        CohereModelFileSpec(relativePath: "cohere_decoder_cache_external_v3.mlmodelc/model.mil", expectedBytes: 198_499),
        CohereModelFileSpec(relativePath: "cohere_decoder_cache_external_v3.mlmodelc/weights/weight.bin", expectedBytes: 167_981_120),
        CohereModelFileSpec(relativePath: "vocab.json", expectedBytes: 322_131),
    ]

    static let totalExpectedBytes: Int64 = files.reduce(0) { $0 + $1.expectedBytes }
}

/// Manages on-disk storage and resumable download of Cohere Transcribe 2 Nano.
actor CohereModelManager {
    private let modelsRoot: URL
    private let manifest: [CohereModelFileSpec]
    private let baseURL: URL
    private let sessionConfiguration: URLSessionConfiguration
    private let log = Logger(subsystem: "app.Oto", category: "cohere-model")

    private(set) var state: CohereModelState = .notInstalled {
        didSet {
            guard state != oldValue else { return }
            for continuation in observers.values {
                continuation.yield(state)
            }
        }
    }

    private var observers: [UUID: AsyncStream<CohereModelState>.Continuation] = [:]
    private let cachedInstalledDir = Mutex<URL?>(nil)
    private var activeTask: Task<Void, Never>?
    private var cancelledByUser = false
    /// Actor-isolated high-water mark so out-of-order async progress Tasks
    /// or retries never move the progress bar backwards.
    private var highWaterDownloadedBytes: Int64 = 0
    /// Optional callback invoked before deleting the installed model so an active
    /// `CohereSpeechService` releases its `MLModel` handles cleanly first.
    private var onWillDeleteModel: (@Sendable () async -> Void)?
    /// Optional callback invoked right after atomic install to run a one-time
    /// Core ML / ANE compilation pass so the user's very first dictation is instant.
    private var onOptimizeModel: (@Sendable (URL) async -> Void)?

    init(
        modelsRoot: URL? = nil,
        manifest: [CohereModelFileSpec] = CohereModelManifest.files,
        baseURL: URL = CohereModelManifest.repoBaseURL,
        session: URLSession? = nil
    ) {
        if let modelsRoot {
            self.modelsRoot = modelsRoot
        } else if let appSupport = try? LocalPersistence.defaultDirectory() {
            self.modelsRoot = appSupport.appendingPathComponent("Models", isDirectory: true)
        } else {
            self.modelsRoot = FileManager.default.temporaryDirectory.appendingPathComponent("OtoModels", isDirectory: true)
        }
        self.manifest = manifest
        self.baseURL = baseURL
        if let session {
            self.sessionConfiguration = session.configuration
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60 * 60 // 1 hour max for slow links
            config.waitsForConnectivity = false
            self.sessionConfiguration = config
        }
        let initialState = Self.inspectDiskState(modelsRoot: self.modelsRoot, manifest: manifest)
        self.state = initialState
        if case .installed = initialState {
            let dir = self.modelsRoot.appendingPathComponent(CohereModelManifest.modelDirectoryName, isDirectory: true)
            self.cachedInstalledDir.withLock { $0 = dir }
        }
    }

    func setWillDeleteHandler(_ handler: (@Sendable () async -> Void)?) {
        onWillDeleteModel = handler
    }

    func setOptimizeHandler(_ handler: (@Sendable (URL) async -> Void)?) {
        onOptimizeModel = handler
    }

    nonisolated var finalModelDirectory: URL {
        modelsRoot.appendingPathComponent(CohereModelManifest.modelDirectoryName, isDirectory: true)
    }

    nonisolated var stagingDirectory: URL {
        modelsRoot.appendingPathComponent(CohereModelManifest.stagingDirectoryName, isDirectory: true)
    }

    /// Synchronous disk readiness check (safe from any context; never touches network).
    nonisolated func currentDiskState() -> CohereModelState {
        Self.inspectDiskState(modelsRoot: modelsRoot, manifest: manifest)
    }

    nonisolated func installedModelDirectoryIfReady() -> URL? {
        if let cached = cachedInstalledDir.withLock({ $0 }) {
            let marker = cached.appendingPathComponent(CohereModelManifest.readyMarkerFilename)
            if FileManager.default.fileExists(atPath: marker.path) {
                return cached
            }
            cachedInstalledDir.withLock { $0 = nil }
        }
        if case .installed = Self.inspectDiskState(modelsRoot: modelsRoot, manifest: manifest) {
            let dir = finalModelDirectory
            cachedInstalledDir.withLock { $0 = dir }
            return dir
        }
        return nil
    }

    func stateUpdates() -> AsyncStream<CohereModelState> {
        let id = UUID()
        let current = state
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            observers[id] = continuation
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeObserver(id) }
            }
        }
    }

    private func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    func refreshStateFromDisk() -> CohereModelState {
        guard activeTask == nil else { return state }
        cachedInstalledDir.withLock { $0 = nil }
        let inspected = Self.inspectDiskState(modelsRoot: modelsRoot, manifest: manifest)
        if case .installed = inspected {
            let dir = finalModelDirectory
            cachedInstalledDir.withLock { $0 = dir }
        }
        state = inspected
        return inspected
    }

    /// Starts a fresh download or resumes an interrupted one. Idempotent while already downloading.
    func startOrResumeDownload() {
        guard activeTask == nil else { return }
        if case .installed = Self.inspectDiskState(modelsRoot: modelsRoot, manifest: manifest) {
            state = Self.inspectDiskState(modelsRoot: modelsRoot, manifest: manifest)
            return
        }
        cancelledByUser = false
        let total = manifest.reduce(Int64(0)) { $0 + $1.expectedBytes }
        let existing = Self.stagedBytes(in: stagingDirectory, manifest: manifest)
        highWaterDownloadedBytes = existing
        state = .downloading(downloadedBytes: existing, totalBytes: total)

        activeTask = Task { [weak self] in
            await self?.runDownloadLoop()
        }
    }

    /// Cancels an active download (or discards an interrupted download) and removes
    /// ALL temporary staging files so no unfinished artifacts remain on disk.
    func cancelDownload() async {
        cancelledByUser = true
        if let task = activeTask {
            task.cancel()
            await task.value
        }
        activeTask = nil
        Self.removeDirectoryIfExists(stagingDirectory)
        state = Self.inspectDiskState(modelsRoot: modelsRoot, manifest: manifest)
        log.info("cohere download cancelled and staging cleaned")
    }

    /// Removes the installed model (and any staging directory) to reclaim disk space.
    func deleteModel() async {
        cancelledByUser = true
        if let task = activeTask {
            task.cancel()
            await task.value
        }
        activeTask = nil
        await onWillDeleteModel?()
        Self.removeDirectoryIfExists(stagingDirectory)
        Self.removeDirectoryIfExists(finalModelDirectory)
        cachedInstalledDir.withLock { $0 = nil }
        state = .notInstalled
        log.info("cohere model deleted from disk")
    }

    // MARK: - Download Engine

    private func runDownloadLoop() async {
        defer { activeTask = nil }

        let totalBytes = manifest.reduce(Int64(0)) { $0 + $1.expectedBytes }
        let fm = FileManager.default

        do {
            try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        } catch {
            state = .failed(reason: "Could not create model folder: \(error.localizedDescription)")
            return
        }

        for file in manifest {
            if Task.isCancelled || cancelledByUser {
                Self.removeDirectoryIfExists(stagingDirectory)
                state = .notInstalled
                return
            }

            let finalFileURL = stagingDirectory.appendingPathComponent(file.relativePath)
            // Already completed in a prior session before interruption.
            if Self.fileSize(at: finalFileURL) == file.expectedBytes {
                continue
            }

            do {
                try await downloadFileWithRetry(file: file, totalBytes: totalBytes)
            } catch is CancellationError {
                Self.removeDirectoryIfExists(stagingDirectory)
                state = .notInstalled
                return
            } catch let urlError as URLError where urlError.code == .cancelled {
                Self.removeDirectoryIfExists(stagingDirectory)
                state = .notInstalled
                return
            } catch let error as CohereDownloadError {
                switch error {
                case .interrupted(let reason):
                    let done = Self.stagedBytes(in: stagingDirectory, manifest: manifest)
                    state = .interrupted(downloadedBytes: done, totalBytes: totalBytes, reason: reason)
                    log.notice("cohere download interrupted at \(done, privacy: .public)/\(totalBytes, privacy: .public): \(reason, privacy: .public)")
                case .fatal(let reason):
                    Self.removeDirectoryIfExists(stagingDirectory)
                    state = .failed(reason: reason)
                    log.error("cohere download failed: \(reason, privacy: .public)")
                }
                return
            } catch {
                let done = Self.stagedBytes(in: stagingDirectory, manifest: manifest)
                if Self.isRecoverableNetworkError(error) {
                    state = .interrupted(
                        downloadedBytes: done,
                        totalBytes: totalBytes,
                        reason: "Connection interrupted. Resume to continue."
                    )
                } else {
                    Self.removeDirectoryIfExists(stagingDirectory)
                    state = .failed(reason: error.localizedDescription)
                }
                return
            }
        }

        // All files downloaded: verify integrity and atomically promote into final directory.
        state = .verifying
        do {
            try verifyAndPromoteStaging()
            let installedBytes = Self.verifiedInstalledBytes(in: finalModelDirectory, manifest: manifest)
            if let onOptimizeModel {
                state = .optimizing
                await onOptimizeModel(finalModelDirectory)
            }
            guard !Task.isCancelled, !cancelledByUser else { return }
            let installedDir = finalModelDirectory
            cachedInstalledDir.withLock { $0 = installedDir }
            state = .installed(diskBytes: installedBytes)
            log.info("cohere model verified, optimized, and installed (\(installedBytes, privacy: .public) bytes)")
        } catch {
            Self.removeDirectoryIfExists(stagingDirectory)
            state = .failed(reason: "Verification failed: \(error.localizedDescription)")
            log.error("cohere model verification failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func downloadFileWithRetry(file: CohereModelFileSpec, totalBytes: Int64) async throws {
        let maxAttempts = 3
        var lastError: Error?

        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            do {
                try await downloadSingleFileResumable(file: file, totalBytes: totalBytes)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch let failure as CohereDownloadError {
                if case .fatal = failure { throw failure }
                lastError = failure
            } catch {
                guard Self.isRecoverableNetworkError(error) else {
                    throw CohereDownloadError.fatal(error.localizedDescription)
                }
                lastError = error
            }

            if attempt < maxAttempts {
                let delaySeconds = attempt == 1 ? 1 : 3
                try await Task.sleep(for: .seconds(delaySeconds))
            }
        }

        let message = (lastError as? LocalizedError)?.errorDescription
            ?? "Connection interrupted. Click Resume to continue."
        throw CohereDownloadError.interrupted(message)
    }

    private func downloadSingleFileResumable(file: CohereModelFileSpec, totalBytes: Int64) async throws {
        let fm = FileManager.default
        let destURL = stagingDirectory.appendingPathComponent(file.relativePath)
        let partURL = destURL.appendingPathExtension("part")

        try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var existingPartBytes = Self.fileSize(at: partURL) ?? 0
        if existingPartBytes > file.expectedBytes {
            try? fm.removeItem(at: partURL)
            existingPartBytes = 0
        }

        let baseOtherBytes = Self.stagedBytes(in: stagingDirectory, manifest: manifest, excluding: file.relativePath)

        // If a prior crash left a 100%-complete `.part` file on disk, promote
        // it directly instead of requesting `Range: bytes=<size>-` (HTTP 416).
        if existingPartBytes == file.expectedBytes, file.expectedBytes > 0 {
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.moveItem(at: partURL, to: destURL)
            state = .downloading(
                downloadedBytes: min(baseOtherBytes + existingPartBytes, totalBytes),
                totalBytes: totalBytes
            )
            return
        }

        let remoteURL = baseURL.appendingPathComponent(file.relativePath)
        var request = URLRequest(url: remoteURL)
        request.httpMethod = "GET"
        if existingPartBytes > 0 {
            request.setValue("bytes=\(existingPartBytes)-", forHTTPHeaderField: "Range")
        }

        let writtenThisFile = try await ResumableFileStream.download(
            request: request,
            to: partURL,
            existingBytes: existingPartBytes,
            sessionConfiguration: sessionConfiguration,
            onProgress: { [weak self] fileBytes in
                guard let self else { return }
                let combined = min(baseOtherBytes + fileBytes, totalBytes)
                Task { await self.emitDownloadProgress(downloadedBytes: combined, totalBytes: totalBytes) }
            }
        )

        guard writtenThisFile == file.expectedBytes else {
            // Stream ended early (truncated TCP connection) — keep `.part` for resume!
            throw CohereDownloadError.interrupted("Connection dropped mid-file. Resume to continue.")
        }

        if fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        try fm.moveItem(at: partURL, to: destURL)

        let monotonic = min(max(highWaterDownloadedBytes, baseOtherBytes + writtenThisFile), totalBytes)
        highWaterDownloadedBytes = monotonic
        state = .downloading(
            downloadedBytes: monotonic,
            totalBytes: totalBytes
        )
    }

    private func emitDownloadProgress(downloadedBytes: Int64, totalBytes: Int64) {
        guard case .downloading = state else { return }
        let monotonic = min(max(highWaterDownloadedBytes, downloadedBytes), totalBytes)
        guard monotonic >= highWaterDownloadedBytes else { return }
        highWaterDownloadedBytes = monotonic
        state = .downloading(downloadedBytes: monotonic, totalBytes: totalBytes)
    }

    private func verifyAndPromoteStaging() throws {
        let fm = FileManager.default
        for file in manifest {
            let url = stagingDirectory.appendingPathComponent(file.relativePath)
            guard let size = Self.fileSize(at: url), size == file.expectedBytes else {
                throw CohereDownloadError.fatal("Incomplete file: \(file.relativePath)")
            }
        }

        // Verify vocab.json parses cleanly before trusting the bundle.
        let vocabURL = stagingDirectory.appendingPathComponent("vocab.json")
        let vocabData = try Data(contentsOf: vocabURL)
        let parsed = try JSONSerialization.jsonObject(with: vocabData)
        guard parsed is [String: Any] || parsed is [Any] else {
            throw CohereDownloadError.fatal("vocab.json has unexpected format.")
        }

        let markerURL = stagingDirectory.appendingPathComponent(CohereModelManifest.readyMarkerFilename)
        try Data("v1\n".utf8).write(to: markerURL, options: .atomic)

        try fm.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        if fm.fileExists(atPath: finalModelDirectory.path) {
            try fm.removeItem(at: finalModelDirectory)
        }
        try fm.moveItem(at: stagingDirectory, to: finalModelDirectory)
    }

    // MARK: - Pure Disk Inspection Helpers

    nonisolated static func inspectDiskState(
        modelsRoot: URL,
        manifest: [CohereModelFileSpec] = CohereModelManifest.files
    ) -> CohereModelState {
        let finalDir = modelsRoot.appendingPathComponent(CohereModelManifest.modelDirectoryName, isDirectory: true)
        let stagingDir = modelsRoot.appendingPathComponent(CohereModelManifest.stagingDirectoryName, isDirectory: true)

        let marker = finalDir.appendingPathComponent(CohereModelManifest.readyMarkerFilename)
        if FileManager.default.fileExists(atPath: marker.path) {
            let verified = verifiedInstalledBytes(in: finalDir, manifest: manifest)
            let expected = manifest.reduce(Int64(0)) { $0 + $1.expectedBytes }
            if verified == expected, expected > 0 {
                return .installed(diskBytes: verified)
            }
        }

        let staged = stagedBytes(in: stagingDir, manifest: manifest)
        if staged > 0 {
            let total = manifest.reduce(Int64(0)) { $0 + $1.expectedBytes }
            return .interrupted(
                downloadedBytes: min(staged, total),
                totalBytes: total,
                reason: "Download paused. Resume to continue or Cancel to remove partial files."
            )
        }

        return .notInstalled
    }

    nonisolated static func verifiedInstalledBytes(
        in directory: URL,
        manifest: [CohereModelFileSpec]
    ) -> Int64 {
        var total: Int64 = 0
        for file in manifest {
            let url = directory.appendingPathComponent(file.relativePath)
            guard let size = fileSize(at: url), size == file.expectedBytes else {
                return 0
            }
            total += size
        }
        return total
    }

    nonisolated static func stagedBytes(
        in stagingDir: URL,
        manifest: [CohereModelFileSpec],
        excluding excludedPath: String? = nil
    ) -> Int64 {
        var total: Int64 = 0
        for file in manifest where file.relativePath != excludedPath {
            let finalURL = stagingDir.appendingPathComponent(file.relativePath)
            if let done = fileSize(at: finalURL), done == file.expectedBytes {
                total += done
                continue
            }
            let partURL = finalURL.appendingPathExtension("part")
            if let partial = fileSize(at: partURL) {
                total += min(partial, file.expectedBytes)
            }
        }
        return total
    }

    nonisolated private static func fileSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize
        else { return nil }
        return Int64(size)
    }

    nonisolated private static func removeDirectoryIfExists(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    nonisolated private static func isRecoverableNetworkError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch nsError.code {
        case NSURLErrorTimedOut,
             NSURLErrorCannotFindHost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorNotConnectedToInternet,
             NSURLErrorInternationalRoamingOff,
             NSURLErrorDataNotAllowed:
            return true
        default:
            return false
        }
    }
}

nonisolated private enum CohereDownloadError: Error, LocalizedError {
    case interrupted(String)
    case fatal(String)

    var errorDescription: String? {
        switch self {
        case .interrupted(let msg), .fatal(let msg): return msg
        }
    }
}

/// Chunked `URLSessionDataDelegate` writer for resumable downloads with minimal
/// CPU overhead and immediate Swift Task cancellation support.
nonisolated private final class ResumableFileStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let partURL: URL
    private let existingBytes: Int64
    private let onProgress: @Sendable (Int64) -> Void
    private let queue = OperationQueue()

    private var fileHandle: FileHandle?
    /// Guarded by `lock` at EVERY access (reset in the response handler
    /// and reads in didComplete previously ran unlocked).
    private var totalWritten: Int64 = 0
    /// High-water mark so reported progress never moves backwards within
    /// a download (resume resets totalWritten to the on-disk byte count).
    private var maxProgressReported: Int64 = 0
    private var lastEmit = ContinuousClock.now
    private var continuation: CheckedContinuation<Int64, Error>?
    private var activeTask: URLSessionDataTask?
    private var session: URLSession?
    private var finished = false
    private let lock = NSLock()

    private init(
        partURL: URL,
        existingBytes: Int64,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) {
        self.partURL = partURL
        self.existingBytes = existingBytes
        self.onProgress = onProgress
        self.queue.maxConcurrentOperationCount = 1
        self.queue.name = "app.Oto.cohere.download"
        super.init()
    }

    static func download(
        request: URLRequest,
        to partURL: URL,
        existingBytes: Int64,
        sessionConfiguration: URLSessionConfiguration,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws -> Int64 {
        let stream = ResumableFileStream(
            partURL: partURL,
            existingBytes: existingBytes,
            onProgress: onProgress
        )
        return try await withTaskCancellationHandler {
            try await stream.run(request: request, configuration: sessionConfiguration)
        } onCancel: {
            stream.cancel()
        }
    }

    private func run(request: URLRequest, configuration: URLSessionConfiguration) async throws -> Int64 {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            let alreadyCancelled = self.finished
            if alreadyCancelled {
                lock.unlock()
                cont.resume(throwing: CancellationError())
                return
            }
            self.continuation = cont
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            self.session = session
            let task = session.dataTask(with: request)
            self.activeTask = task
            lock.unlock()

            task.resume()
        }
    }

    private func cancel() {
        lock.lock()
        let task = activeTask
        let sess = session
        lock.unlock()
        task?.cancel()
        sess?.invalidateAndCancel()
        complete(with: .failure(CancellationError()))
    }

    private func complete(with result: Result<Int64, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        let handle = fileHandle
        fileHandle = nil
        let sess = session
        session = nil
        activeTask = nil
        lock.unlock()

        struct FinalizeBox: @unchecked Sendable {
            let handle: FileHandle?
            let session: URLSession?
            let continuation: CheckedContinuation<Int64, Error>?
            let result: Result<Int64, Error>
            func run() {
                try? handle?.synchronize()
                try? handle?.close()
                session?.finishTasksAndInvalidate()
                continuation?.resume(with: result)
            }
        }
        let box = FinalizeBox(handle: handle, session: sess, continuation: cont, result: result)
        // `handle.write` runs on `queue` (maxConcurrentOperationCount == 1)
        // outside `lock`, so closing on `queue` guarantees zero concurrent
        // FileHandle access while keeping completion synchronous when already
        // on `queue`.
        if OperationQueue.current === queue || handle == nil {
            box.run()
        } else {
            queue.addOperation { box.run() }
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            complete(with: .failure(CohereDownloadError.interrupted("Unexpected server response.")))
            return
        }

        let appendMode: Bool
        switch http.statusCode {
        case 206:
            let contentRange = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            let expectedPrefix = "bytes \(existingBytes)-"
            let fm = FileManager.default
            if existingBytes > 0,
               contentRange.hasPrefix(expectedPrefix),
               fm.fileExists(atPath: partURL.path)
            {
                appendMode = true
            } else {
                try? fm.removeItem(at: partURL)
                completionHandler(.cancel)
                complete(with: .failure(CohereDownloadError.interrupted("Resume range mismatch; retrying from start.")))
                return
            }
        case 200:
            appendMode = false
        case 416:
            try? FileManager.default.removeItem(at: partURL)
            completionHandler(.cancel)
            complete(with: .failure(CohereDownloadError.interrupted("Download range reset; retrying.")))
            return
        case 429:
            completionHandler(.cancel)
            complete(with: .failure(CohereDownloadError.interrupted("Rate limited by server (HTTP 429). Resume to continue.")))
            return
        case 400..<500:
            completionHandler(.cancel)
            complete(with: .failure(CohereDownloadError.fatal("Model file unavailable (HTTP \(http.statusCode)).")))
            return
        default:
            completionHandler(.cancel)
            complete(with: .failure(CohereDownloadError.interrupted("Server temporarily unavailable (HTTP \(http.statusCode)).")))
            return
        }

        lock.lock()
        guard !finished else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        lock.unlock()

        do {
            let fm = FileManager.default
            let resetValue: Int64
            if !appendMode {
                try? fm.removeItem(at: partURL)
                fm.createFile(atPath: partURL.path, contents: nil)
                resetValue = 0
            } else if !fm.fileExists(atPath: partURL.path) {
                fm.createFile(atPath: partURL.path, contents: nil)
                resetValue = 0
            } else {
                resetValue = existingBytes
            }
            lock.lock()
            totalWritten = resetValue
            maxProgressReported = resetValue
            lock.unlock()
            let handle = try FileHandle(forWritingTo: partURL)
            if appendMode {
                let endOffset = try handle.seekToEnd()
                guard endOffset == UInt64(existingBytes) else {
                    try? handle.close()
                    try? fm.removeItem(at: partURL)
                    completionHandler(.cancel)
                    complete(with: .failure(CohereDownloadError.interrupted("Partial file size mismatch; retrying from start.")))
                    return
                }
            }
            lock.lock()
            if finished {
                lock.unlock()
                try? handle.close()
                completionHandler(.cancel)
                return
            }
            fileHandle = handle
            lock.unlock()
            completionHandler(.allow)
        } catch {
            completionHandler(.cancel)
            complete(with: .failure(CohereDownloadError.fatal("Disk write failed: \(error.localizedDescription)")))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished, let handle = fileHandle else {
            lock.unlock()
            return
        }
        lock.unlock()

        // Serialized on `queue` (maxConcurrentOperationCount == 1); write
        // outside `lock` so cancellation and progress reads never stall on I/O.
        var writeError: Error?
        do {
            try handle.write(contentsOf: data)
        } catch {
            writeError = error
        }

        if let writeError {
            dataTask.cancel()
            complete(with: .failure(CohereDownloadError.fatal("Disk write failed: \(writeError.localizedDescription)")))
            return
        }

        var shouldEmit = false
        var bytesSnapshot: Int64 = 0
        lock.lock()
        if !finished {
            totalWritten += Int64(data.count)
            maxProgressReported = max(maxProgressReported, totalWritten)
            let now = ContinuousClock.now
            if lastEmit.duration(to: now) >= .milliseconds(120) {
                lastEmit = now
                shouldEmit = true
                bytesSnapshot = maxProgressReported
            }
        }
        lock.unlock()

        if shouldEmit {
            onProgress(bytesSnapshot)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            if let urlError = error as? URLError, urlError.code == .cancelled {
                complete(with: .failure(CancellationError()))
            } else {
                complete(with: .failure(error))
            }
        } else {
            lock.lock()
            maxProgressReported = max(maxProgressReported, totalWritten)
            let finalTotal = maxProgressReported
            lock.unlock()
            onProgress(finalTotal)
            complete(with: .success(finalTotal))
        }
    }
}
