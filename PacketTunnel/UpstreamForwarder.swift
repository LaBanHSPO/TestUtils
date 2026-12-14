import Foundation
import Network
import TestKitShared
import TunnelCore

/// Relays DNS queries that are not mapped to the upstream resolver, one
/// `NWConnection` (UDP) per in-flight query.
///
/// Rules from the brief and the plan:
/// - at most 64 queries in flight; beyond that the query is dropped (the caller
///   logs `dropped`);
/// - the pending key is `(clientPort, txid)` and a duplicate replaces the older
///   entry;
/// - 3 s timeout, after which the caller replies SERVFAIL;
/// - the upstream payload is returned byte-for-byte (txid included), never
///   re-encoded.
///
/// All state lives on one serial queue; `NWConnection` callbacks are delivered
/// on that same queue.
final class UpstreamForwarder {
    enum ForwardError: Error, Equatable {
        case capacityExceeded
        case timedOut
        case connectionFailed
        case cancelled
    }

    private struct Pending {
        let id: UUID
        let connection: NWConnection
        let timer: DispatchSourceTimer
        let completion: (Result<Data, ForwardError>) -> Void
    }

    private let queue: DispatchQueue
    private let logger: ExtensionLogger
    private let upstreamPort: UInt16
    private let timeout: TimeInterval
    private var upstreamHost: String
    private var pending = ForwarderPendingMap<Pending>(capacity: TestKitConstants.maxConcurrentForwarders)
    private var isCancelled = false

    init(
        queue: DispatchQueue,
        upstreamHost: String,
        upstreamPort: UInt16 = TestKitConstants.dnsPort,
        timeout: TimeInterval = TestKitConstants.forwarderTimeoutSeconds,
        capacity: Int = TestKitConstants.maxConcurrentForwarders,
        logger: ExtensionLogger
    ) {
        self.queue = queue
        self.upstreamHost = upstreamHost
        self.upstreamPort = upstreamPort
        self.timeout = timeout
        self.pending = ForwarderPendingMap<Pending>(capacity: capacity)
        self.logger = logger
    }

    /// Applies a new upstream from Settings after a reload. Queries already in
    /// flight finish against the old server.
    func updateUpstreamHost(_ host: String) {
        upstreamHost = host
    }

    /// Forwards one query. `completion` is always called on `queue`.
    func forward(packet: UDPPacket, transactionID: UInt16, completion: @escaping (Result<Data, ForwardError>) -> Void) {
        guard !isCancelled else {
            completion(.failure(.cancelled))
            return
        }
        let key = ForwarderKey(clientPort: packet.sourcePort, transactionID: transactionID)

        if let existing = pending.value(for: key) {
            pending.remove(key)
            existing.timer.cancel()
            existing.connection.cancel()
            existing.completion(.failure(.cancelled))
        } else if pending.isFull {
            logger.warning("dropping DNS query: \(TestKitConstants.maxConcurrentForwarders) already in flight")
            completion(.failure(.capacityExceeded))
            return
        }

        guard let port = NWEndpoint.Port(rawValue: upstreamPort) else {
            completion(.failure(.connectionFailed))
            return
        }
        let connection = NWConnection(host: NWEndpoint.Host(upstreamHost), port: port, using: .udp)
        let id = UUID()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let entry = Pending(id: id, connection: connection, timer: timer, completion: completion)
        guard pending.insert(entry, for: key, at: Date()) else {
            completion(.failure(.capacityExceeded))
            return
        }

        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.logger.warning("upstream DNS timeout for \(key.transactionID)")
            self.finish(key: key, id: id, result: .failure(.timedOut))
        }
        timer.resume()

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed:
                self.finish(key: key, id: id, result: .failure(.connectionFailed))
            default:
                break
            }
        }
        connection.start(queue: queue)
        connection.send(content: Data(packet.payload), completion: .contentProcessed { [weak self] error in
            guard let self, error != nil else { return }
            self.finish(key: key, id: id, result: .failure(.connectionFailed))
        })
        connection.receiveMessage { [weak self] data, _, _, _ in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.finish(key: key, id: id, result: .success(data))
            } else {
                self.finish(key: key, id: id, result: .failure(.connectionFailed))
            }
        }
    }

    /// Cancels every in-flight query; each pending completion receives
    /// `.cancelled`, so the caller never waits forever.
    func cancelAll() {
        isCancelled = true
        let entries = pending.keys.compactMap { pending.value(for: $0) }
        pending.removeAll()
        for entry in entries {
            entry.timer.cancel()
            entry.connection.cancel()
            entry.completion(.failure(.cancelled))
        }
    }

    // MARK: - Private

    private func finish(key: ForwarderKey, id: UUID, result: Result<Data, ForwardError>) {
        guard let entry = pending.value(for: key), entry.id == id else { return }
        pending.remove(key)
        entry.timer.setEventHandler {}
        entry.timer.cancel()
        entry.connection.cancel()
        entry.completion(result)
    }
}
