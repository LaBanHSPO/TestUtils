import Foundation
import Network

/// One-shot local HTTP server used by the "Install via Safari" route: it serves
/// only `ca.cer` on `127.0.0.1:<port>` and stops after the first download.
final class LocalCertificateServer {
    private let certificate: Data
    private let port: UInt16
    private let queue = DispatchQueue(label: "com.pan.testkit.ca-server")
    private var listener: NWListener?
    private var served = false

    /// Called on the main queue after the certificate has been written once.
    var onServed: (() -> Void)?

    init(certificate: Data, port: UInt16 = 8787) {
        self.certificate = certificate
        self.port = port
    }

    var urlString: String { "http://127.0.0.1:\(port)/ca.cer" }

    var isRunning: Bool { listener != nil }

    func start() throws {
        stop()
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "testkit.ca-server", code: 1)
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)

        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.stateUpdateHandler = { state in
            if case .failed = state {
                // Nothing to do: the UI shows the URL only while running.
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handle(_ connection: NWConnection) {
        connection.stateUpdateHandler = { state in
            if case .ready = state {
                connection.receive(
                    minimumIncompleteLength: 1,
                    maximumLength: 16_384
                ) { [weak self] data, _, _, error in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    if let data, !data.isEmpty, self.isHTTPRequest(data) {
                        self.sendCertificate(over: connection)
                    } else if error != nil {
                        connection.cancel()
                    } else {
                        // Ignore non-HTTP noise (for example a TLS probe).
                        connection.cancel()
                    }
                }
            }
        }
        connection.start(queue: queue)
    }

    private func isHTTPRequest(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        return text.hasPrefix("GET ") || text.hasPrefix("HEAD ")
    }

    private func sendCertificate(over connection: NWConnection) {
        var response = Data("""
        HTTP/1.1 200 OK\r
        Content-Type: application/x-x509-ca-cert\r
        Content-Length: \(certificate.count)\r
        Connection: close\r
        \r

        """.utf8)
        response.append(certificate)
        connection.send(content: response, completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            guard let self else { return }
            DispatchQueue.main.async {
                self.markServed()
            }
        })
    }

    private func markServed() {
        guard !served else { return }
        served = true
        stop()
        onServed?()
    }
}
