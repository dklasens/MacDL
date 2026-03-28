import Foundation
import Combine
import os

/// Downloads a URL to /dev/null in a loop using multiple concurrent connections.
/// Data accounting uses a lock on the delegate queue; UI updates happen on a 1s timer.
@MainActor
final class DownloadEngine: NSObject, ObservableObject {

    // MARK: - Published state (updated once per second by timer)
    @Published var isRunning = false
    @Published var currentSpeed: Double = 0
    @Published var totalBytesAllTime: Int64 = 0
    @Published var currentLoopBytes: Int64 = 0
    @Published var expectedBytes: Int64 = 0
    @Published var loopCount: Int = 0
    @Published var status: String = "Idle"
    @Published var lastError: String? = nil
    @Published var speedHistory: [Double] = []
    @Published var activeThreads: Int = 0
    @Published var serverIP: String = "—"

    // MARK: - Settings
    var stallTimeoutSeconds: Double = 10
    var threadCount: Int = 1

    // MARK: - Private
    private var fileURL: URL?
    private var supportsRanges = false
    private var contentLength: Int64 = 0

    private var session: URLSession?
    private var activeTasks: [Int: URLSessionDataTask] = [:]
    private var taskToThread: [Int: Int] = [:]
    private var completedThreads: Set<Int> = []
    private var loopGeneration: Int = 0

    private var speedTimer: Timer?
    private var watchdogTimer: Timer?
    private let maxHistoryPoints = 30

    private let counters = DelegateCounters()

    // MARK: - Public API

    func start(urlString: String) {
        guard let url = URL(string: urlString), url.scheme == "http" || url.scheme == "https" else {
            status = "Invalid URL"
            return
        }
        fileURL = url
        lastError = nil
        loopCount = 0
        totalBytesAllTime = 0
        currentLoopBytes = 0
        speedHistory = []
        loopGeneration = 0
        serverIP = "—"
        counters.reset()

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 0
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpMaximumConnectionsPerHost = 8
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)

        isRunning = true
        status = "Probing server…"
        probeAndStart(url: url)
    }

    func stop() {
        isRunning = false
        loopGeneration += 1
        cancelActiveTasks()
        session?.invalidateAndCancel()
        session = nil
        speedTimer?.invalidate()
        watchdogTimer?.invalidate()
        currentSpeed = 0
        activeThreads = 0
        status = "Stopped"
    }

    // MARK: - Probe

    private func probeAndStart(url: URL) {
        guard let session else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        session.dataTask(with: request) { [weak self] _, response, error in
            Task { @MainActor in
                guard let self, self.isRunning else { return }

                if let error {
                    self.lastError = error.localizedDescription
                    self.supportsRanges = false
                    self.contentLength = 0
                } else if let http = response as? HTTPURLResponse {
                    let acceptRanges = http.value(forHTTPHeaderField: "Accept-Ranges") ?? ""
                    self.supportsRanges = acceptRanges.lowercased() == "bytes"
                    self.contentLength = http.expectedContentLength > 0 ? http.expectedContentLength : 0
                }

                self.beginDownload()
            }
        }.resume()
    }

    // MARK: - Download lifecycle

    private func beginDownload() {
        guard isRunning, let url = fileURL, let session else { return }

        loopGeneration += 1
        let gen = loopGeneration

        currentLoopBytes = 0
        expectedBytes = contentLength
        completedThreads = []
        taskToThread = [:]
        counters.resetForNewLoop()

        let effectiveThreads: Int
        if supportsRanges && contentLength > 0 && threadCount > 1 {
            effectiveThreads = threadCount
            status = "Downloading (\(effectiveThreads) threads)…"
        } else {
            effectiveThreads = 1
            if threadCount > 1 && !supportsRanges {
                status = "Server doesn't support ranges – 1 thread"
            } else {
                status = "Downloading…"
            }
        }
        activeThreads = effectiveThreads
        counters.configureThreads(count: effectiveThreads)

        let chunkSize = contentLength > 0 ? contentLength / Int64(effectiveThreads) : 0

        for i in 0..<effectiveThreads {
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

            if effectiveThreads > 1 && contentLength > 0 {
                let start = Int64(i) * chunkSize
                let end = (i == effectiveThreads - 1) ? (contentLength - 1) : (Int64(i + 1) * chunkSize - 1)
                request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
            }

            let task = session.dataTask(with: request)
            activeTasks[i] = task
            taskToThread[task.taskIdentifier] = i
            counters.setTaskMapping(taskIdentifier: task.taskIdentifier, threadIdx: i)
            task.resume()
        }

        startTimers(generation: gen)
    }

    private func cancelActiveTasks() {
        for (_, task) in activeTasks { task.cancel() }
        activeTasks.removeAll()
        taskToThread.removeAll()
        completedThreads.removeAll()
    }

    // MARK: - Timers

    private func startTimers(generation: Int) {
        speedTimer?.invalidate()
        watchdogTimer?.invalidate()

        speedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.loopGeneration == generation else { return }

                let windowBytes = self.counters.drainWindowBytes()
                let loopBytes = self.counters.readLoopBytes()

                self.currentSpeed = Double(windowBytes)
                self.totalBytesAllTime += windowBytes
                self.currentLoopBytes = loopBytes

                self.speedHistory.append(Double(windowBytes))
                if self.speedHistory.count > self.maxHistoryPoints {
                    self.speedHistory.removeFirst()
                }
            }
        }

        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRunning, self.loopGeneration == generation else { return }
                let stalls = self.counters.checkStalls(
                    stallTimeout: self.stallTimeoutSeconds,
                    connectTimeout: max(self.stallTimeoutSeconds, 30)
                )
                if let stalledThread = stalls {
                    self.status = "Stall on thread \(stalledThread + 1) – restarting…"
                    self.lastError = "Stall on thread \(stalledThread + 1)"
                    self.cancelActiveTasks()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        self?.beginDownload()
                    }
                }
            }
        }
    }

    private func threadFinished(_ threadIdx: Int, error: Error?, generation: Int) {
        guard isRunning, generation == loopGeneration else { return }

        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            lastError = "Thread \(threadIdx + 1): \(error.localizedDescription)"
            status = "Error – restarting in 2s…"
            cancelActiveTasks()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.beginDownload()
            }
            return
        }

        completedThreads.insert(threadIdx)
        activeTasks.removeValue(forKey: threadIdx)
        activeThreads = activeTasks.count

        if activeTasks.isEmpty {
            loopCount += 1
            let windowBytes = counters.drainWindowBytes()
            let loopBytes = counters.readLoopBytes()
            totalBytesAllTime += windowBytes
            currentLoopBytes = loopBytes
            status = "Loop \(loopCount) complete – restarting…"
            beginDownload()
        }
    }

    private func didResolveServerIP(_ ip: String) {
        if serverIP == "—" {
            serverIP = ip
        }
    }
}

// MARK: - Thread-safe counters

/// Lock-protected counters accessed from URLSession delegate queue.
/// The delegate callback (addBytes) only does a lock + integer increments —
/// no allocations, no main actor hops, no Date objects.
final class DelegateCounters: @unchecked Sendable {
    private var lock = os_unfair_lock()

    private var windowBytes: Int64 = 0
    private var loopBytes: Int64 = 0
    private var threadLastData: [Int: CFAbsoluteTime] = [:]
    private var threadHasData: [Int: Bool] = [:]
    private var taskToThread: [Int: Int] = [:]

    func reset() {
        os_unfair_lock_lock(&lock)
        windowBytes = 0
        loopBytes = 0
        threadLastData.removeAll()
        threadHasData.removeAll()
        taskToThread.removeAll()
        os_unfair_lock_unlock(&lock)
    }

    func resetForNewLoop() {
        os_unfair_lock_lock(&lock)
        windowBytes = 0
        loopBytes = 0
        threadLastData.removeAll()
        threadHasData.removeAll()
        taskToThread.removeAll()
        os_unfair_lock_unlock(&lock)
    }

    func configureThreads(count: Int) {
        let now = CFAbsoluteTimeGetCurrent()
        os_unfair_lock_lock(&lock)
        for i in 0..<count {
            threadLastData[i] = now
            threadHasData[i] = false
        }
        os_unfair_lock_unlock(&lock)
    }

    func setTaskMapping(taskIdentifier: Int, threadIdx: Int) {
        os_unfair_lock_lock(&lock)
        taskToThread[taskIdentifier] = threadIdx
        os_unfair_lock_unlock(&lock)
    }

    /// Hot path — called from delegate queue on every data chunk.
    /// Only a lock + integer adds + dictionary lookup. No allocations.
    func addBytes(_ count: Int64, forTask taskIdentifier: Int) {
        let now = CFAbsoluteTimeGetCurrent()
        os_unfair_lock_lock(&lock)
        windowBytes += count
        loopBytes += count
        if let threadIdx = taskToThread[taskIdentifier] {
            threadLastData[threadIdx] = now
            threadHasData[threadIdx] = true
        }
        os_unfair_lock_unlock(&lock)
    }

    func drainWindowBytes() -> Int64 {
        os_unfair_lock_lock(&lock)
        let val = windowBytes
        windowBytes = 0
        os_unfair_lock_unlock(&lock)
        return val
    }

    func readLoopBytes() -> Int64 {
        os_unfair_lock_lock(&lock)
        let val = loopBytes
        os_unfair_lock_unlock(&lock)
        return val
    }

    func checkStalls(stallTimeout: Double, connectTimeout: Double) -> Int? {
        let now = CFAbsoluteTimeGetCurrent()
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        for (threadIdx, lastTime) in threadLastData {
            let elapsed = now - lastTime
            let hasData = threadHasData[threadIdx] ?? false
            let timeout = hasData ? stallTimeout : connectTimeout
            if elapsed > timeout {
                return threadIdx
            }
        }
        return nil
    }
}

// MARK: - URLSessionDataDelegate

extension DownloadEngine: URLSessionDataDelegate {

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                                didReceive response: URLResponse,
                                completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.allow)
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                                didReceive data: Data) {
        // Hot path — lock-only counter update, no main actor hop, no allocations
        counters.addBytes(Int64(data.count), forTask: dataTask.taskIdentifier)
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        let taskId = task.taskIdentifier
        Task { @MainActor in
            let gen = self.loopGeneration
            if let threadIdx = self.taskToThread[taskId] {
                self.threadFinished(threadIdx, error: error, generation: gen)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didFinishCollecting metrics: URLSessionTaskMetrics) {
        for metric in metrics.transactionMetrics {
            if let remoteAddress = metric.remoteAddress {
                Task { @MainActor in
                    self.didResolveServerIP(remoteAddress)
                }
                return
            }
        }
    }
}
