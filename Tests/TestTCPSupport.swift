import Foundation
import Network
import XCTest

/// Minimal Network.framework helpers so the proxy integration tests need no
/// third-party test server (and no NIO import in the test bundle).
final class TestTCPServer {
    enum Mode {
        /// Answers any request with a fixed 200 response.
        case http(body: String)
        /// Echoes every received chunk back.
        case echo
        /// Accepts and immediately closes.
        case closeImmediately
        /// Accepts and never answers.
        case hang
    }

    private(set) var port: UInt16 = 0
    private let mode: Mode
    private let queue = DispatchQueue(label: "testkit.test.tcp.server")
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private let lock = NSLock()
    private(set) var receivedRequests: [String] = []

    init(mode: Mode) {
        self.mode = mode
    }

    func start() throws {
        // Bind to 127.0.0.1 explicitly. The Simulator shares the Mac's network
        // stack, and a wildcard listener loses connections to any host process
        // already bound to 127.0.0.1 on the same port (the test then talks to
        // an unrelated server). An explicit bind fails on collision instead.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = false
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            throw NSError(domain: "test.server", code: 1)
        }
        self.port = port
    }

    func stop() {
        lock.lock()
        let connections = self.connections
        self.connections.removeAll()
        lock.unlock()
        for connection in connections {
            connection.cancel()
        }
        listener?.cancel()
        listener = nil
    }

    var lastRequest: String? {
        lock.lock()
        defer { lock.unlock() }
        return receivedRequests.last
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()

        switch mode {
        case .closeImmediately:
            connection.start(queue: queue)
            connection.cancel()
        case .hang:
            connection.start(queue: queue)
        case .echo:
            connection.start(queue: queue)
            receiveLoop(connection) { [weak connection] data in
                connection?.send(content: data, completion: .contentProcessed { _ in })
            }
        case .http(let body):
            connection.start(queue: queue)
            var buffer = Data()
            receiveLoop(connection) { [weak self] data in
                buffer.append(data)
                guard let text = String(data: buffer, encoding: .utf8),
                      text.contains("\r\n\r\n")
                else { return }
                self?.lock.lock()
                self?.receivedRequests.append(text)
                self?.lock.unlock()
                let response = """
                HTTP/1.1 200 OK\r
                Content-Type: text/plain\r
                Content-Length: \(body.utf8.count)\r
                Connection: close\r
                \r
                \(body)
                """
                connection.send(
                    content: Data(response.utf8),
                    completion: .contentProcessed { _ in connection.cancel() }
                )
            }
        }
    }

    private func receiveLoop(
        _ connection: NWConnection,
        handler: @escaping (Data) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                handler(data)
            }
            if isComplete || error != nil {
                return
            }
            self?.receiveLoop(connection, handler: handler)
        }
    }
}

final class TestTCPClient {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "testkit.test.tcp.client")
    private let lock = NSLock()
    private var buffer = Data()
    private let closed = DispatchSemaphore(value: 0)
    private var isClosed = false

    init(port: UInt16) {
        connection = NWConnection(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: port) ?? .any,
            using: .tcp
        )
    }

    func connect(timeout: TimeInterval = 5) throws {
        let ready = DispatchSemaphore(value: 0)
        var failure: Error?
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready.signal()
            case .failed(let error):
                failure = error
                ready.signal()
            default:
                break
            }
        }
        connection.start(queue: queue)
        guard ready.wait(timeout: .now() + timeout) == .success, failure == nil else {
            throw failure ?? NSError(domain: "test.client", code: 1)
        }
        receive()
    }

    func send(_ text: String) {
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
    }

    func send(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func close() {
        connection.cancel()
    }

    /// Waits for the peer to close and returns everything received.
    func collectUntilClosed(timeout: TimeInterval) -> Data {
        _ = closed.wait(timeout: .now() + timeout)
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    /// Polls until the received text contains `needle` (for tunnels that stay
    /// open after the CONNECT response).
    func waitForText(_ needle: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = String(data: snapshot(), encoding: .utf8), text.contains(needle) {
                return true
            }
            usleep(20_000)
        }
        return false
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lock.lock()
                self.buffer.append(data)
                self.lock.unlock()
            }
            if isComplete || error != nil {
                self.markClosed()
                return
            }
            self.receive()
        }
    }

    private func markClosed() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        lock.unlock()
        closed.signal()
    }
}
