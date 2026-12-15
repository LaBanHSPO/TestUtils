import Foundation
import TestKitShared

/// One editable request header row.
struct EditableHeader: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var value: String
}

/// What came back from a repeated request. The body is capped; `truncated`
/// says the server sent more than was kept.
struct RepeatResponse: Equatable {
    var status: Int
    var headers: [CapturedHeader]
    var body: Data
    var truncated: Bool
    var durationMs: Int
}

enum RepeatRequestError: LocalizedError, Equatable {
    case invalidMethod
    case invalidURL
    case invalidHeader(String)
    case bodyTruncated
    case notHTTPResponse

    var errorDescription: String? {
        switch self {
        case .invalidMethod: return String(localized: "repeat.error.invalidMethod")
        case .invalidURL: return String(localized: "repeat.error.invalidURL")
        case .invalidHeader(let name):
            return String(format: String(localized: "repeat.error.invalidHeader"), name)
        case .bodyTruncated: return String(localized: "repeat.body.truncated")
        case .notHTTPResponse: return String(localized: "repeat.error.notHTTP")
        }
    }
}

/// Sends one request. A protocol so the view model is testable without a
/// network.
protocol RepeatRequestSending {
    func send(_ request: URLRequest, bodyLimit: Int) async throws -> RepeatResponse
}

/// The only `URLSession` use in the app. Ephemeral, with no cookie storage and
/// no cache, so repeating a request leaves nothing behind.
struct URLSessionRepeatSender: RepeatRequestSending {
    static let timeout: TimeInterval = 30

    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        return configuration
    }

    func send(_ request: URLRequest, bodyLimit: Int) async throws -> RepeatResponse {
        let session = URLSession(configuration: Self.makeConfiguration())
        defer { session.finishTasksAndInvalidate() }
        let started = Date()
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw RepeatRequestError.notHTTPResponse }

        var body = Data()
        var truncated = false
        for try await byte in bytes {
            if body.count >= bodyLimit {
                truncated = true
                break
            }
            body.append(byte)
        }
        bytes.task.cancel()

        let headers = http.allHeaderFields.compactMap { key, value -> CapturedHeader? in
            guard let name = key as? String else { return nil }
            return CapturedHeader(name: name, value: "\(value)")
        }.sorted { $0.name.lowercased() < $1.name.lowercased() }

        return RepeatResponse(
            status: http.statusCode,
            headers: headers,
            body: body,
            truncated: truncated,
            durationMs: Int(Date().timeIntervalSince(started) * 1_000)
        )
    }
}

/// Repeat Request: prefilled from a captured session, editable, sent with an
/// ephemeral `URLSession`. If the host is inspected, the repeated request goes
/// through the proxy and is captured like any other request.
@MainActor
final class RepeatRequestViewModel: ObservableObject {
    enum BodyState: Equatable {
        case none
        case loading
        /// Editable UTF-8 text in `bodyText`.
        case text
        /// Not text: sent byte-exact, not editable.
        case binary(Data)
        /// The capture was cut at the limit; sending it would be wrong.
        case truncated
        /// The body file is gone (cleared or pruned).
        case missing
    }

    static let responseBodyLimit = 5 * 1_024 * 1_024

    /// Set by the client stack (URLSession) or meaningless on a replay.
    static let droppedHeaders: Set<String> = [
        "host", "content-length", "connection", "proxy-connection", "keep-alive",
        "transfer-encoding", "proxy-authorization", "proxy-authenticate", "te", "upgrade"
    ]

    @Published var method: String
    @Published var url: String
    @Published var headers: [EditableHeader]
    @Published var bodyText = ""
    @Published private(set) var bodyState: BodyState
    @Published private(set) var isSending = false
    @Published private(set) var response: RepeatResponse?
    @Published var errorMessage: String?

    private let session: CapturedSession
    private let bodyStore: BodyStore
    private let sender: RepeatRequestSending

    init(session: CapturedSession, bodyStore: BodyStore = BodyStore(), sender: RepeatRequestSending = URLSessionRepeatSender()) {
        self.session = session
        self.bodyStore = bodyStore
        self.sender = sender
        self.method = session.method
        self.url = session.urlString
        self.headers = session.requestHeaders
            .filter { !Self.droppedHeaders.contains($0.name.lowercased()) }
            .map { EditableHeader(name: $0.name, value: $0.value) }
        if session.requestTruncated {
            bodyState = .truncated
        } else if session.hasRequestBody {
            bodyState = .loading
        } else {
            bodyState = .none
        }
    }

    /// A CONNECT tunnel or a bypassed host has no request line to replay.
    static func canRepeat(_ session: CapturedSession) -> Bool {
        let method = session.method.uppercased()
        return !method.isEmpty && method != "CONNECT" && !session.host.isEmpty
    }

    var canSend: Bool {
        guard !isSending else { return false }
        switch bodyState {
        case .loading, .truncated, .missing: return false
        case .none, .text, .binary: return true
        }
    }

    func loadBody() async {
        guard bodyState == .loading else { return }
        let store = bodyStore
        let id = session.id
        let data = await Task.detached(priority: .userInitiated) {
            store.read(sessionId: id, kind: .request, limit: SessionExporter.bodyReadLimit)
        }.value
        guard let data else {
            bodyState = .missing
            return
        }
        if let text = CurlBuilder.shellSafeText(data) {
            bodyText = text
            bodyState = .text
        } else {
            bodyState = .binary(data)
        }
    }

    func addHeader() {
        headers.append(EditableHeader(name: "", value: ""))
    }

    func removeHeaders(at offsets: IndexSet) {
        headers.remove(atOffsets: offsets)
    }

    /// Validates the edited fields and builds the request. Empty header rows are
    /// ignored; anything else invalid is an error, never silently dropped.
    func buildRequest() throws -> URLRequest {
        let method = self.method.trimmingCharacters(in: .whitespaces).uppercased()
        guard !method.isEmpty, method.allSatisfy(Self.isTokenCharacter) else {
            throw RepeatRequestError.invalidMethod
        }
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target = URL(string: trimmedURL),
              let scheme = target.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = target.host, !host.isEmpty else {
            throw RepeatRequestError.invalidURL
        }

        var request = URLRequest(url: target, timeoutInterval: URLSessionRepeatSender.timeout)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        for header in headers {
            let name = header.name.trimmingCharacters(in: .whitespaces)
            if name.isEmpty && header.value.isEmpty { continue }
            guard !name.isEmpty, name.allSatisfy(Self.isTokenCharacter),
                  !header.value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) else {
                throw RepeatRequestError.invalidHeader(name.isEmpty ? "?" : name)
            }
            request.addValue(header.value, forHTTPHeaderField: name)
        }

        switch bodyState {
        case .text:
            if !bodyText.isEmpty { request.httpBody = Data(bodyText.utf8) }
        case .binary(let data):
            request.httpBody = data
        case .truncated:
            throw RepeatRequestError.bodyTruncated
        case .none, .loading, .missing:
            break
        }
        return request
    }

    func send() async {
        errorMessage = nil
        let request: URLRequest
        do {
            request = try buildRequest()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        isSending = true
        defer { isSending = false }
        do {
            response = try await sender.send(request, bodyLimit: Self.responseBodyLimit)
        } catch {
            response = nil
            errorMessage = error.localizedDescription
        }
    }

    /// RFC 9110 `tchar`.
    private static func isTokenCharacter(_ character: Character) -> Bool {
        guard character.isASCII, let ascii = character.asciiValue else { return false }
        if (0x30...0x39).contains(ascii) || (0x41...0x5A).contains(ascii) || (0x61...0x7A).contains(ascii) {
            return true
        }
        return "!#$%&'*+-.^_`|~".contains(character)
    }
}
