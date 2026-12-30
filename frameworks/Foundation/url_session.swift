import Foundation

private final class TransferCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func activate(_ task: URLSessionTask) {
        lock.lock()
        let cancelled = self.cancelled
        if !cancelled { self.task = task }
        lock.unlock()
        if cancelled { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        self.task = nil
        lock.unlock()
        task?.cancel()
    }
}

extension URLSession {
    private func transfer<Result: Sendable>(
        delegate: URLSessionTaskDelegate?,
        create: (@escaping @Sendable (Result?, URLResponse?, Error?) -> Void) -> URLSessionTask?
    ) async throws -> (Result, URLResponse) {
        let cancellation = TransferCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = create { result, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let result, let response {
                        continuation.resume(returning: (result, response))
                    } else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
                guard let task else { return }
                if let delegate { task.delegate = delegate }
                // Foundation's async overlay requests an inline completion and tells CFNetwork
                // to leave the downloaded file in place when the completion returns.
                task.setValue(true, forKey: "_callCompletionHandlerInline")
                if task is URLSessionDownloadTask {
                    task.setValue(true, forKey: "_keepDownloadTaskFile")
                }
                task.resume()
                cancellation.activate(task)
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    public func upload(for request: URLRequest, fromFile fileURL: URL,
                       delegate: URLSessionTaskDelegate?) async throws -> (Data, URLResponse) {
        try await transfer(delegate: delegate) { completion in
            uploadTask(with: request, fromFile: fileURL, completionHandler: completion)
        }
    }

    public func download(for request: URLRequest, delegate: URLSessionTaskDelegate?) async throws -> (URL, URLResponse) {
        try await transfer(delegate: delegate) { completion in
            downloadTask(with: request, completionHandler: completion)
        }
    }

    public func download(from url: URL, delegate: URLSessionTaskDelegate?) async throws -> (URL, URLResponse) {
        try await transfer(delegate: delegate) { completion in
            downloadTask(with: url, completionHandler: completion)
        }
    }

    public func download(resumeFrom resumeData: Data, delegate: URLSessionTaskDelegate?) async throws -> (URL, URLResponse) {
        try await transfer(delegate: delegate) { completion in
            downloadTask(withResumeData: resumeData, completionHandler: completion)
        }
    }
}
