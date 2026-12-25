import CryptoKit
import Foundation
import Synchronization

/// Fetches things from the internet and explains in plain words when that doesn't work.
enum Download {
    /// A small document.
    static func data(from url: URL) async throws(EngineError) -> Data {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            if let problem = problem(with: response) { throw problem }
            return data
        } catch { throw EngineError(downloading: error) }
    }

    /// Fetches a release to `destination` and makes sure it is the file GitHub describes.
    ///
    /// `progress` gets the number of bytes so far, about ten times a second.
    static func release(_ release: EngineRelease, to destination: URL, progress: @escaping @Sendable (Int64) -> Void,
                        verifying: () -> Void) async throws(EngineError) {
        let transfer = Transfer(destination: destination, expectedSize: release.size, progress: progress)
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
        defer { session.invalidateAndCancel() } // The session holds on to its delegate until then.
        try await transfer.run(session.downloadTask(with: release.url)).get()
        verifying()
        guard sha256(of: destination) == release.sha256.lowercased() else { throw .checksumMismatch }
    }

    /// Lowercase hex. Reads in pieces: there is no need to have the whole file in memory.
    static func sha256(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hash = SHA256()
        while let piece = try? handle.read(upToCount: 1 << 20), !piece.isEmpty { hash.update(data: piece) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static let configuration: URLSessionConfiguration = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30 // Of silence, not in total.
        configuration.timeoutIntervalForResource = 3600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }()

    fileprivate static func problem(with response: URLResponse?) -> EngineError? {
        guard let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) else { return nil }
        return switch status {
        // Sixty questions an hour per network address, shared by everybody behind the same router.
        case 403, 429: .downloadFailed("GitHub has had too many requests from this network. It accepts new ones within an hour.")
        default: .downloadFailed("GitHub answered with an error (\(status)).")
        }
    }
}

/// `URLSession`'s async methods don't report progress, so this takes the classic route.
final class Transfer: NSObject, URLSessionDownloadDelegate, Sendable {
    private struct State {
        var continuation: CheckedContinuation<Result<Void, EngineError>, Never>?
        /// How it ended, which can be before there is a `continuation`: canceling works at any time.
        var result: Result<Void, EngineError>?
        var failure: EngineError?
        var lastReport: ContinuousClock.Instant?
    }
    private let state = Mutex(State())
    private let destination: URL
    private let expectedSize: Int64
    private let progress: @Sendable (Int64) -> Void

    init(destination: URL, expectedSize: Int64, progress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.expectedSize = expectedSize
        self.progress = progress
    }

    func run(_ task: URLSessionDownloadTask) async -> Result<Void, EngineError> {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let result = state.withLock { state in
                    if state.result == nil { state.continuation = continuation }
                    return state.result
                }
                if let result { continuation.resume(returning: result) } else { task.resume() }
            }
        } onCancel: { task.cancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > expectedSize {
            state.withLock { $0.failure = $0.failure ?? Download.problem(with: downloadTask.response) ?? .checksumMismatch }
            return downloadTask.cancel()
        }
        let isDue = state.withLock { state in
            let now = ContinuousClock.now
            if let last = state.lastReport, last.duration(to: now) < .milliseconds(100), totalBytesWritten < expectedSize { return false }
            state.lastReport = now
            return true
        }
        if isDue { progress(totalBytesWritten) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is gone as soon as this returns.
        var failure = Download.problem(with: downloadTask.response)
        if failure == nil {
            do { try FileManager.default.moveItem(at: location, to: destination) } catch { failure = EngineError(downloading: error) }
        }
        if failure == nil, (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) != expectedSize { failure = .checksumMismatch }
        state.withLock { $0.failure = $0.failure ?? failure }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (continuation, result) = state.withLock { state in
            defer { state.continuation = nil }
            let failure = state.failure ?? error.map { EngineError(downloading: $0) }
            let result: Result<Void, EngineError> = failure.map { .failure($0) } ?? .success(())
            state.result = result
            return (state.continuation, result)
        }
        continuation?.resume(returning: result)
    }
}

extension EngineError {
    /// Whoever started the installation gave it up. Nothing to alert anyone about.
    public static let cancelled = EngineError.downloadFailed("The installation was canceled.")
    /// There is no room for the download or what is inside it.
    public static let diskFull = EngineError.downloadFailed("There isn’t enough free space on this Mac.")

    init(downloading error: any Error) {
        if let error = error as? EngineError { self = error; return }
        if error is CancellationError { self = .cancelled; return }
        let chain = sequence(first: error as NSError) { $0.userInfo[NSUnderlyingErrorKey] as? NSError }
        if chain.contains(where: { ($0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOSPC)) || ($0.domain == NSCocoaErrorDomain && $0.code == NSFileWriteOutOfSpaceError) }) {
            self = .diskFull
            return
        }
        self = switch (error as? URLError)?.code {
        case .cancelled: .cancelled
        case .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff: .offline
        case .timedOut: .downloadFailed("The connection is too slow or was interrupted.")
        default: .downloadFailed(error.localizedDescription)
        }
    }
}
