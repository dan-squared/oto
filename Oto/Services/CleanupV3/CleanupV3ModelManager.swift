//
//  CleanupV3ModelManager.swift
//  Oto
//
//  Lifecycle and resumable downloader for Hex CleanupTaggerV3.1 (~30 MB INT8
//  ModernBERT Core ML token tagger, MIT License via anomalyco/hex).
//
//  Guarantees (matching CohereModelManager & Oto product boundary):
//  - Never downloads on shortcut press (explicit Settings action only).
//  - Streams to `.partial` with HTTP Range resumption, verifies exact byte size
//    and SHA-256 digest before unpacking via `CleanupV3Archive`.
//  - Atomically promotes into `Application Support/Oto/Models/cleanup-v3/` with
//    a `.pin` receipt and pre-compiles `CleanupTaggerV3.mlpackage` into a
//    content-hashed `.mlmodelc` so the very first dictation runs in ~15–30 ms.
//

import CoreML
import CryptoKit
import Foundation
import os
import Synchronization

nonisolated enum CleanupV3ModelState: Equatable, Sendable {
    case notInstalled
    case downloading(downloadedBytes: Int64, totalBytes: Int64)
    case verifying
    case compiling
    case installed(diskBytes: Int64)
    case failed(reason: String)

    var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }

    var isBusy: Bool {
        switch self {
        case .downloading, .verifying, .compiling: return true
        default: return false
        }
    }

    var progressFraction: Double {
        switch self {
        case .downloading(let done, let total):
            guard total > 0 else { return 0 }
            return min(max(Double(done) / Double(total), 0), 1)
        case .verifying, .compiling, .installed:
            return 1
        case .notInstalled, .failed:
            return 0
        }
    }

    nonisolated static func == (lhs: CleanupV3ModelState, rhs: CleanupV3ModelState) -> Bool {
        switch (lhs, rhs) {
        case (.notInstalled, .notInstalled), (.verifying, .verifying), (.compiling, .compiling):
            return true
        case (.downloading(let a1, let a2), .downloading(let b1, let b2)):
            return a1 == b1 && a2 == b2
        case (.installed(let a), .installed(let b)):
            return a == b
        case (.failed(let a), .failed(let b)):
            return a == b
        default:
            return false
        }
    }
}

nonisolated enum CleanupV3ModelArtifact {
    static let tag = "model-cleanup-tagger-3"
    static let asset = "HexCleanupTagger-3-macos.zip"
    static let expectedBytes: Int64 = 30_444_561
    static let expectedSHA256 = "7fe0c6d2d0330ad0ed7ceaf82c518cef4c04b12b28dfd12490a7dca9cdc1f603"
    static let rootDirectoryName = "cleanup-v3"
    static let packageName = "CleanupTaggerV3.mlpackage"
    static let precompiledName = "CleanupTaggerV3.mlmodelc"
    static let tokenizerName = "tokenizer.json"
    static let runtimeName = "runtime.json"
    static let pinName = ".pin"
    static let archiveLimits = CleanupV3Archive.Limits(entries: 64, bytes: 64 << 20)

    static var downloadURL: URL {
        URL(string: "https://github.com/anomalyco/hex/releases/download/\(tag)/\(asset)")!
    }
}

actor CleanupV3ModelManager {
    private let modelsRoot: URL
    private let downloadURL: URL
    private let expectedBytes: Int64
    private let expectedSHA256: String
    private let sessionConfiguration: URLSessionConfiguration
    private let log = Logger(subsystem: "app.Oto", category: "cleanup-v3-model")

    private let cachedReadyDir = Mutex<URL?>(nil)

    private(set) var state: CleanupV3ModelState = .notInstalled {
        didSet {
            if case .installed = state {
                cachedReadyDir.withLock { $0 = finalModelDirectory }
            } else {
                cachedReadyDir.withLock { $0 = nil }
            }
            guard state != oldValue else { return }
            for continuation in observers.values {
                continuation.yield(state)
            }
        }
    }

    private var observers: [UUID: AsyncStream<CleanupV3ModelState>.Continuation] = [:]
    private var activeTask: Task<Void, Never>?
    private var cancelledByUser = false
    private var onWillDeleteModel: (@Sendable () async -> Void)?
    private var onInstalledModel: (@Sendable (URL) async -> Void)?

    init(
        modelsRoot: URL? = nil,
        downloadURL: URL = CleanupV3ModelArtifact.downloadURL,
        expectedBytes: Int64 = CleanupV3ModelArtifact.expectedBytes,
        expectedSHA256: String = CleanupV3ModelArtifact.expectedSHA256
    ) {
        if let modelsRoot {
            self.modelsRoot = modelsRoot
        } else if let appSupport = try? LocalPersistence.defaultDirectory() {
            self.modelsRoot = appSupport.appendingPathComponent("Models", isDirectory: true)
        } else {
            self.modelsRoot = FileManager.default.temporaryDirectory.appendingPathComponent("OtoModels", isDirectory: true)
        }
        self.downloadURL = downloadURL
        self.expectedBytes = expectedBytes
        self.expectedSHA256 = expectedSHA256

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 15
        config.waitsForConnectivity = false
        self.sessionConfiguration = config

        let initial = Self.inspectDiskState(
            modelsRoot: self.modelsRoot,
            expectedSHA256: expectedSHA256
        )
        self.state = initial
        if case .installed = initial {
            let dir = self.modelsRoot.appendingPathComponent(CleanupV3ModelArtifact.rootDirectoryName, isDirectory: true)
            self.cachedReadyDir.withLock { $0 = dir }
        }
    }

    func setWillDeleteHandler(_ handler: (@Sendable () async -> Void)?) {
        onWillDeleteModel = handler
    }

    func setInstalledHandler(_ handler: (@Sendable (URL) async -> Void)?) {
        onInstalledModel = handler
    }

    nonisolated var finalModelDirectory: URL {
        modelsRoot.appendingPathComponent(CleanupV3ModelArtifact.rootDirectoryName, isDirectory: true)
    }

    nonisolated var partialArchiveURL: URL {
        modelsRoot.appendingPathComponent("\(CleanupV3ModelArtifact.asset).partial", isDirectory: false)
    }

    nonisolated func installedModelDirectoryIfReady() -> URL? {
        cachedReadyDir.withLock { $0 }
    }

    func stateUpdates() -> AsyncStream<CleanupV3ModelState> {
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

    func refreshStateFromDisk() -> CleanupV3ModelState {
        guard activeTask == nil else { return state }
        let inspected = Self.inspectDiskState(modelsRoot: modelsRoot, expectedSHA256: expectedSHA256)
        state = inspected
        return inspected
    }

    func startDownload() {
        guard activeTask == nil else { return }
        let current = Self.inspectDiskState(modelsRoot: modelsRoot, expectedSHA256: expectedSHA256)
        if case .installed = current {
            state = current
            return
        }
        cancelledByUser = false
        let existing = Self.fileSize(at: partialArchiveURL) ?? 0
        state = .downloading(downloadedBytes: min(existing, expectedBytes), totalBytes: expectedBytes)
        activeTask = Task { [weak self] in
            await self?.runDownloadAndInstall()
        }
    }

    func cancelDownload() async {
        cancelledByUser = true
        if let task = activeTask {
            task.cancel()
            await task.value
        }
        activeTask = nil
        try? FileManager.default.removeItem(at: partialArchiveURL)
        try? FileManager.default.removeItem(at: stagingDirectory)
        state = Self.inspectDiskState(modelsRoot: modelsRoot, expectedSHA256: expectedSHA256)
    }

    func deleteModel() async {
        cancelledByUser = true
        if let task = activeTask {
            task.cancel()
            await task.value
        }
        activeTask = nil
        await onWillDeleteModel?()
        try? FileManager.default.removeItem(at: partialArchiveURL)
        try? FileManager.default.removeItem(at: stagingDirectory)
        try? FileManager.default.removeItem(at: finalModelDirectory)
        state = .notInstalled
        log.info("cleanup v3 model deleted from disk")
    }

    // MARK: - Private download & atomic install

    private nonisolated var stagingDirectory: URL {
        modelsRoot.appendingPathComponent(".\(CleanupV3ModelArtifact.rootDirectoryName).unpacking", isDirectory: true)
    }

    private func runDownloadAndInstall() async {
        defer { activeTask = nil }
        highWaterDownloadedBytes = 0
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
            var dir = modelsRoot
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? dir.setResourceValues(rv)
        } catch {
            state = .failed(reason: "Could not create Models folder: \(error.localizedDescription)")
            return
        }

        let partial = partialArchiveURL
        var existingBytes = Self.fileSize(at: partial) ?? 0
        if existingBytes > expectedBytes {
            try? fm.removeItem(at: partial)
            existingBytes = 0
        }

        if existingBytes < expectedBytes {
            var request = URLRequest(url: downloadURL)
            request.httpMethod = "GET"
            if existingBytes > 0 {
                request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
            }

            do {
                let totalExpected = expectedBytes
                let written = try await CleanupV3ResumableStream.download(
                    request: request,
                    to: partial,
                    existingBytes: existingBytes,
                    sessionConfiguration: sessionConfiguration
                ) { [weak self] bytes in
                    guard let self else { return }
                    Task { await self.emitProgress(downloaded: min(bytes, totalExpected), total: totalExpected) }
                }
                guard written == expectedBytes else {
                    state = .failed(reason: "Download ended early (\(written) of \(expectedBytes) bytes). Retry to resume.")
                    return
                }
            } catch is CancellationError {
                try? fm.removeItem(at: partial)
                state = .notInstalled
                return
            } catch let urlError as URLError where urlError.code == .cancelled {
                try? fm.removeItem(at: partial)
                state = .notInstalled
                return
            } catch {
                state = .failed(reason: error.localizedDescription)
                return
            }
        }

        guard !Task.isCancelled, !cancelledByUser else {
            try? fm.removeItem(at: partial)
            state = .notInstalled
            return
        }

        state = .verifying
        do {
            let actualSize = Self.fileSize(at: partial) ?? 0
            guard actualSize == expectedBytes else {
                try? fm.removeItem(at: partial)
                throw CleanupV3StoreError.sizeMismatch(got: actualSize, expected: expectedBytes)
            }
            let digest = try Self.sha256(of: partial)
            guard digest == expectedSHA256 else {
                try? fm.removeItem(at: partial)
                throw CleanupV3StoreError.checksumMismatch
            }

            try? fm.removeItem(at: stagingDirectory)
            try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
            try CleanupV3Archive.unpack(
                archive: partial,
                destination: stagingDirectory,
                root: CleanupV3ModelArtifact.rootDirectoryName,
                limits: CleanupV3ModelArtifact.archiveLimits
            )
            let extracted = stagingDirectory.appendingPathComponent(
                CleanupV3ModelArtifact.rootDirectoryName,
                isDirectory: true
            )
            try Data(expectedSHA256.utf8).write(
                to: extracted.appendingPathComponent(CleanupV3ModelArtifact.pinName),
                options: .atomic
            )
            guard Self.isBundleValid(in: extracted, expectedSHA256: expectedSHA256) else {
                throw CleanupV3StoreError.invalidBundle
            }

            // Compile BEFORE promotion: a compile failure must leave any
            // previously installed model untouched (the old flow deleted
            // the working model, moved the new one in, and only then
            // compiled — a failure stranded the user with no model).
            state = .compiling
            _ = try await Self.resolveCompiledModelURL(in: extracted)
            guard !Task.isCancelled, !cancelledByUser else { return }

            // Swap: move the old model aside, move the new one in, and
            // restore the old on failure. The backup lives inside staging,
            // so the cleanup below removes it after a successful swap.
            let backupURL = stagingDirectory.appendingPathComponent(
                "previous-\(UUID().uuidString)", isDirectory: true)
            var movedAside = false
            if fm.fileExists(atPath: finalModelDirectory.path) {
                try fm.moveItem(at: finalModelDirectory, to: backupURL)
                movedAside = true
            }
            do {
                try fm.moveItem(at: extracted, to: finalModelDirectory)
            } catch {
                if movedAside {
                    try? fm.moveItem(at: backupURL, to: finalModelDirectory)
                }
                throw error
            }
            try? fm.removeItem(at: stagingDirectory)
            try? fm.removeItem(at: partial)
        } catch {
            try? fm.removeItem(at: stagingDirectory)
            state = .failed(reason: error.localizedDescription)
            log.error("cleanup v3 verification/unpack failed: \(error.localizedDescription, privacy: .public)")
            return
        }

        if let onInstalledModel {
            await onInstalledModel(finalModelDirectory)
        }
        let bytes = Self.directorySize(at: finalModelDirectory)
        state = .installed(diskBytes: bytes)
        log.info("cleanup v3 model installed & compiled (\(bytes, privacy: .public) bytes)")
    }

    private var highWaterDownloadedBytes: Int64 = 0

    private func emitProgress(downloaded: Int64, total: Int64) {
        guard case .downloading = state else { return }
        let monotonic = min(max(highWaterDownloadedBytes, downloaded), total)
        highWaterDownloadedBytes = monotonic
        state = .downloading(downloadedBytes: monotonic, totalBytes: total)
    }

    // MARK: - Pure static inspection & compilation helpers

    nonisolated static func inspectDiskState(
        modelsRoot: URL,
        expectedSHA256: String = CleanupV3ModelArtifact.expectedSHA256
    ) -> CleanupV3ModelState {
        let dir = modelsRoot.appendingPathComponent(CleanupV3ModelArtifact.rootDirectoryName, isDirectory: true)
        if isBundleValid(in: dir, expectedSHA256: expectedSHA256) {
            return .installed(diskBytes: directorySize(at: dir))
        }
        return .notInstalled
    }

    nonisolated static func isBundleValid(
        in folder: URL,
        expectedSHA256: String? = CleanupV3ModelArtifact.expectedSHA256
    ) -> Bool {
        let fm = FileManager.default
        guard isRegularFile(folder.appendingPathComponent(CleanupV3ModelArtifact.tokenizerName), fm: fm) else {
            return false
        }
        if let expectedSHA256 {
            guard let pin = try? String(
                contentsOf: folder.appendingPathComponent(CleanupV3ModelArtifact.pinName),
                encoding: .utf8
            ), pin == expectedSHA256 else {
                return false
            }
        }
        guard let runtimeData = try? Data(contentsOf: folder.appendingPathComponent(CleanupV3ModelArtifact.runtimeName)),
              (try? CleanupV3Config.parse(runtimeData)) != nil
        else {
            return false
        }
        return isDirectory(folder.appendingPathComponent(CleanupV3ModelArtifact.packageName), fm: fm)
            || isDirectory(folder.appendingPathComponent(CleanupV3ModelArtifact.precompiledName), fm: fm)
    }

    nonisolated static func resolveCompiledModelURL(in folder: URL) async throws -> URL {
        let fm = FileManager.default
        let precompiled = folder.appendingPathComponent(CleanupV3ModelArtifact.precompiledName, isDirectory: true)
        if isDirectory(precompiled, fm: fm) {
            return precompiled
        }
        let package = folder.appendingPathComponent(CleanupV3ModelArtifact.packageName, isDirectory: true)
        guard isDirectory(package, fm: fm) else {
            throw CleanupV3StoreError.notInstalled
        }
        let hashedName = try compiledModelName(in: folder)
        let target = folder.appendingPathComponent(hashedName, isDirectory: true)
        if isDirectory(target, fm: fm) {
            return target
        }

        let compiledTemp = try await MLModel.compileModel(at: package)
        let staging = folder.appendingPathComponent(".CleanupTaggerV3.compiling", isDirectory: true)
        try? fm.removeItem(at: staging)
        do {
            try fm.moveItem(at: compiledTemp, to: staging)
            if isDirectory(target, fm: fm) {
                try? fm.removeItem(at: staging)
            } else {
                try fm.moveItem(at: staging, to: target)
            }
        } catch {
            try? fm.removeItem(at: compiledTemp)
            try? fm.removeItem(at: staging)
            throw error
        }

        if let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            for entry in entries {
                let name = entry.lastPathComponent
                if name != hashedName && name.hasPrefix("CleanupTaggerV3.") && name.hasSuffix(".mlmodelc") {
                    try? fm.removeItem(at: entry)
                }
            }
        }
        return target
    }

    nonisolated static func compiledModelName(in folder: URL) throws -> String {
        // Fast path: with a valid pin (install-time validated bundle) and
        // exactly one compiled candidate on disk, that candidate IS the
        // compiled name for this package — skip hashing the whole 30–45 MB
        // .mlpackage on every cold load. Any doubt falls through to the
        // authoritative content hash below.
        let fm = FileManager.default
        if let pin = try? String(
            contentsOf: folder.appendingPathComponent(CleanupV3ModelArtifact.pinName),
            encoding: .utf8
        ), pin == CleanupV3ModelArtifact.expectedSHA256,
           let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])
        {
            let candidates = entries.filter {
                let name = $0.lastPathComponent
                return name.hasPrefix("CleanupTaggerV3.")
                    && name.hasSuffix(".mlmodelc")
                    && name != CleanupV3ModelArtifact.precompiledName
                    && isDirectory($0, fm: fm)
            }
            if candidates.count == 1, let only = candidates.first {
                return only.lastPathComponent
            }
        }
        let packageURL = folder.appendingPathComponent(CleanupV3ModelArtifact.packageName, isDirectory: true)
        var hasher = SHA256()
        try hashDirectoryContents(at: packageURL, into: &hasher)
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return "CleanupTaggerV3.\(digest.prefix(16)).mlmodelc"
    }

    private nonisolated static func hashDirectoryContents(at directory: URL, into hasher: inout SHA256) throws {
        let fm = FileManager.default
        let urls = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for entry in urls {
            hasher.update(data: Data(entry.lastPathComponent.utf8))
            if isDirectory(entry, fm: fm) {
                try hashDirectoryContents(at: entry, into: &hasher)
            } else {
                let fileDigest = try sha256(of: entry)
                hasher.update(data: Data(fileDigest.utf8))
            }
        }
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func fileSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize
        else { return nil }
        return Int64(size)
    }

    nonisolated static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else { continue }
            total += Int64(size)
        }
        return total
    }

    private nonisolated static func isDirectory(_ url: URL, fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private nonisolated static func isRegularFile(_ url: URL, fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }
}

nonisolated enum CleanupV3StoreError: Error, Equatable, LocalizedError {
    case notInstalled
    case badStatus(Int)
    case sizeMismatch(got: Int64, expected: Int64)
    case checksumMismatch
    case invalidBundle

    var errorDescription: String? {
        switch self {
        case .notInstalled: "Cleanup model is not installed."
        case .badStatus(let code): "Download failed (HTTP \(code))."
        case .sizeMismatch(let got, let expected): "Downloaded \(got) bytes, expected \(expected)."
        case .checksumMismatch: "Downloaded model failed SHA-256 verification."
        case .invalidBundle: "Cleanup model bundle is incomplete or malformed."
        }
    }
}

/// Lightweight chunked resumable HTTP downloader for the 30 MB CleanupV3 zip.
nonisolated private final class CleanupV3ResumableStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let fileURL: URL
    private let existingBytes: Int64
    private let onProgress: @Sendable (Int64) -> Void
    private let queue = OperationQueue()
    private let lock = NSLock()

    private var fileHandle: FileHandle?
    private var totalWritten: Int64 = 0
    private var lastEmit = ContinuousClock.now
    private var continuation: CheckedContinuation<Int64, Error>?
    private var activeTask: URLSessionDataTask?
    private var session: URLSession?
    private var finished = false

    private init(
        fileURL: URL,
        existingBytes: Int64,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) {
        self.fileURL = fileURL
        self.existingBytes = existingBytes
        self.onProgress = onProgress
        self.queue.maxConcurrentOperationCount = 1
        self.queue.name = "app.Oto.cleanup-v3.download"
        super.init()
    }

    static func download(
        request: URLRequest,
        to fileURL: URL,
        existingBytes: Int64,
        sessionConfiguration: URLSessionConfiguration,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws -> Int64 {
        let stream = CleanupV3ResumableStream(
            fileURL: fileURL,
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
            if finished {
                lock.unlock()
                cont.resume(throwing: CancellationError())
                return
            }
            continuation = cont
            let sess = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            session = sess
            let task = sess.dataTask(with: request)
            activeTask = task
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

        try? handle?.synchronize()
        try? handle?.close()
        sess?.finishTasksAndInvalidate()
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200 || http.statusCode == 206
        else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            completionHandler(.cancel)
            complete(with: .failure(CleanupV3StoreError.badStatus(code)))
            return
        }
        let append = http.statusCode == 206 && existingBytes > 0
        do {
            let fm = FileManager.default
            let initialWritten: Int64
            if !append {
                try? fm.removeItem(at: fileURL)
                fm.createFile(atPath: fileURL.path, contents: nil)
                initialWritten = 0
            } else {
                if !fm.fileExists(atPath: fileURL.path) {
                    fm.createFile(atPath: fileURL.path, contents: nil)
                    initialWritten = 0
                } else {
                    initialWritten = existingBytes
                }
            }
            let handle = try FileHandle(forWritingTo: fileURL)
            if append { try handle.seekToEnd() }
            lock.lock()
            if finished {
                lock.unlock()
                try? handle.close()
                completionHandler(.cancel)
                return
            }
            totalWritten = initialWritten
            fileHandle = handle
            lock.unlock()
            completionHandler(.allow)
        } catch {
            completionHandler(.cancel)
            complete(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var emit: Int64?
        var writeError: Error?
        lock.lock()
        guard !finished, let handle = fileHandle else {
            lock.unlock()
            return
        }
        do {
            try handle.write(contentsOf: data)
            totalWritten += Int64(data.count)
            let now = ContinuousClock.now
            if lastEmit.duration(to: now) >= .milliseconds(100) {
                lastEmit = now
                emit = totalWritten
            }
        } catch {
            writeError = error
        }
        lock.unlock()

        if let writeError {
            dataTask.cancel()
            complete(with: .failure(writeError))
        } else if let emit {
            onProgress(emit)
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
            let finalWritten = totalWritten
            lock.unlock()
            onProgress(finalWritten)
            complete(with: .success(finalWritten))
        }
    }
}
