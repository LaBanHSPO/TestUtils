import CoreFoundation
import Foundation
import TestKitShared
import TunnelCore

/// Owns the query log ring buffer and writes it to the App Group in debounced
/// batches (default every 2 s), never once per query. A clean buffer never
/// touches disk, so an idle tunnel does no writes at all.
///
/// All methods must be called on `queue` (the provider's serial queue).
final class LogFlusher {
    private let queue: DispatchQueue
    private let store: AppGroupStore
    private let interval: TimeInterval
    private let logger: ExtensionLogger
    private var buffer = QueryLogBuffer()
    private var timer: DispatchSourceTimer?
    private var dirty = false

    init(
        queue: DispatchQueue,
        store: AppGroupStore,
        interval: TimeInterval = TestKitConstants.queryLogFlushInterval,
        logger: ExtensionLogger
    ) {
        self.queue = queue
        self.store = store
        self.interval = interval
        self.logger = logger
    }

    func append(_ entry: QueryLogEntry) {
        buffer.append(entry)
        dirty = true
        scheduleFlushIfNeeded()
    }

    func start() {
        // Nothing to do until the first entry arrives; kept for symmetry.
    }

    /// Writes immediately when dirty, cancels the debounce timer.
    func flushNow() {
        timer?.cancel()
        timer = nil
        guard dirty else { return }
        dirty = false
        do {
            try store.writeQueryLog(buffer.snapshot())
            postUpdateNotification()
        } catch {
            logger.error("query log write failed: \(error.localizedDescription)")
        }
    }

    /// Clears the in-memory buffer and the file (Settings > Clear logs).
    func clear() {
        buffer.removeAll()
        dirty = false
        timer?.cancel()
        timer = nil
        store.clearQueryLog()
        postUpdateNotification()
    }

    /// Flushes and stops; called when the tunnel goes down.
    func stop() {
        flushNow()
        timer?.cancel()
        timer = nil
    }

    // MARK: - Private

    private func scheduleFlushIfNeeded() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval)
        timer.setEventHandler { [weak self] in
            self?.flushNow()
        }
        timer.resume()
        self.timer = timer
    }

    private func postUpdateNotification() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(TestKitConstants.Notification.logUpdated as CFString),
            nil,
            nil,
            true
        )
    }
}
