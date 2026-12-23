//
//  HTTPClient.swift
//  KyPost
//
//  URLSession wrapper (spec Phase 2, OkHttp equivalent). Centralizes the
//  pairing-auth headers and HTTP status → error mapping so every client
//  shares one failure model (Ponytail principle #4).
//

import Foundation

/// Shared failure model for all backend calls.
enum NetworkError: Error, Equatable, LocalizedError {
    case invalidURL
    /// 401/403 — pairing credentials rejected; prompt re-scan (spec §3).
    case unauthorized
    /// 403 `{"error":"encryption_setup_required"}` on a mailbox route: the
    /// account must finish encryption setup on the web first (KyPost-Server
    /// docs/E2E_PGP.md "First sign-in setup"). Not a sign-out: the pairing
    /// stays valid. `message` is the server's sentence, when it sent one.
    case encryptionSetupRequired(message: String?)
    /// 400 — the request was malformed, or the account has no mail configured
    /// yet. The relay answers plain text, and the body is the only way to tell
    /// those apart, so it is retained here exactly as 409's is. Deciding what
    /// the text *means* is the relay layer's job, not this one's.
    case badRequest(body: String)
    /// 409 — backend rejected the request state (e.g. expired MFA challenge).
    case conflict(body: String)
    /// 429 — rate limited (e.g. too many pairing attempts, or the
    /// relay's per-device lockout after repeated bad credentials). `retryAfter`
    /// is the `Retry-After` header in seconds, or nil when it was absent or
    /// unparseable — callers must still back off rather than retrying at once.
    case rateLimited(retryAfter: Int?)
    /// The relay presented a different key than the one pinned at pairing
    /// (TOFU). Deliberately distinct from `.transport`: either a legitimate
    /// certificate rotation (clear the pairing and re-pair) or interception.
    case certificateMismatch
    /// The relay's stored pin could not be read from the Keychain, so the
    /// connection was refused rather than left to system trust. Not a
    /// mismatch: nothing was compared, and re-pairing is not the remedy.
    case pinUnreadable
    /// System trust refused the server's certificate chain, or a certificate
    /// in it has a key below RSA-2048 / P-256 (docs/STRONG-CRYPTO.md).
    case certificateRefused
    /// 503 — backend config issue; persistent error, cannot retry (spec §3).
    case serviceUnavailable
    /// The response body exceeded the caller's cap. A hostile or broken relay
    /// must not be able to choose this app's memory footprint.
    case responseTooLarge
    case server(statusCode: Int)
    case transport(description: String)
    case decoding(description: String)

    /// Longest body kept for `badRequest` and `conflict`. The payload is a small JSON
    /// discriminator (RelayMailSource.conflictError); the rest is only ever
    /// interpolated into logs and toasts, so an unbounded body would be a free
    /// way to blow those up.
    static let maxConflictBodyBytes = 8 * 1024

    /// User-facing text for the errors that reach toasts/list banners via
    /// localizedDescription; the rest keep their default rendering.
    var errorDescription: String? {
        switch self {
        case .encryptionSetupRequired(let message):
            message ?? String(localized: "Finish email encryption setup in \(Brand.name) on the web, then come back.")
        case .certificateMismatch:
            String(localized: "The server's security certificate changed and no longer matches this pairing. If your server's certificate was renewed, open a new pairing link from your \(Brand.name) web page (Settings → Security → Devices) to confirm it; otherwise the connection may be intercepted.")
        case .pinUnreadable:
            String(localized: "\(Brand.name) couldn't read this server's certificate pin from the Keychain, so it didn't connect. Unlock this device and try again.")
        case .certificateRefused:
            String(localized: "\(Brand.name) didn't connect: this server's certificate isn't trusted, or uses a key shorter than RSA 2048 or ECDSA P-256.")
        case .responseTooLarge:
            String(localized: "The server sent more data than \(Brand.name) will accept for this request.")
        case .rateLimited(let retryAfter):
            retryAfter.map {
                String(localized: "Too many attempts — try again in \(NetworkError.formatRetryAfter($0)).")
            } ?? String(localized: "Too many attempts — try again later.")
        default:
            nil
        }
    }

    /// Whole minutes once past a minute: a Retry-After of 900 read back as
    /// "900 seconds" is not something a user can act on. Mirrors Android's
    /// `formatRetryAfter`.
    static func formatRetryAfter(_ seconds: Int) -> String {
        switch seconds {
        case ..<60: "\(seconds) seconds"
        case ..<120: "a minute"
        default: "\(seconds / 60) minutes"
        }
    }

    /// Maps a non-2xx HTTP status to its error. 2xx returns nil. `body` is
    /// retained only for 409, where the relay distinguishes a client-protected
    /// send refusal from an ordinary conflict by its payload.
    ///
    /// `retryAfter` is passed in rather than read here: this function sees a
    /// status code and a body, never the headers. Android hit the same wall
    /// and resolved it the same way — the seconds are parsed at the call site
    /// that holds the `HTTPURLResponse`.
    static func from(
        statusCode: Int,
        body: Data = Data(),
        retryAfter: Int? = nil
    ) -> NetworkError? {
        switch statusCode {
        case 200..<300: nil
        case 400: .badRequest(
            body: String(decoding: body.prefix(maxConflictBodyBytes), as: UTF8.self)
        )
        case 403: setupRefusal(in: body) ?? .unauthorized
        case 401: .unauthorized
        case 409: .conflict(
            body: String(decoding: body.prefix(maxConflictBodyBytes), as: UTF8.self)
        )
        case 429: .rateLimited(retryAfter: retryAfter)
        case 503: .serviceUnavailable
        default: .server(statusCode: statusCode)
        }
    }

    var isEncryptionSetupRequired: Bool {
        if case .encryptionSetupRequired = self { true } else { false }
    }

    /// The setup refusal, told apart from a credential 403 by its `error`
    /// code only, never by prose.
    private static func setupRefusal(in body: Data) -> NetworkError? {
        nonisolated struct Refusal: Decodable { var error: String?; var message: String? }
        guard let refusal = try? JSONDecoder().decode(Refusal.self, from: body.prefix(maxConflictBodyBytes)),
              refusal.error == "encryption_setup_required"
        else { return nil }
        let message = refusal.message?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .encryptionSetupRequired(message: message?.isEmpty == false ? message : nil)
    }

    /// `Retry-After` as whole seconds. RFC 9110 also allows an HTTP-date form;
    /// only the delta-seconds form is honoured, and anything else reads as
    /// absent rather than as zero — "retry immediately" is the one answer a
    /// malformed header must not produce.
    static func retryAfterSeconds(from response: HTTPURLResponse) -> Int? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        guard let seconds = Int(raw.trimmingCharacters(in: .whitespaces)), seconds >= 0 else {
            return nil
        }
        return seconds
    }
}

/// Per-device auth credentials, sent as X-Kypost-Device-Id/X-Kypost-Device-Secret
/// headers on every authenticated request. deviceSecret is minted server-side
/// once per successful registration and returned only in that response — see
/// DeviceRegistrationService.performPair.
struct RelayAuth: Equatable, Sendable {
    var deviceId: String
    var deviceSecret: String

    init(deviceId: String, deviceSecret: String) {
        self.deviceId = deviceId
        self.deviceSecret = deviceSecret
    }

    init(pairing: Pairing) {
        self.init(deviceId: pairing.lastDeviceId ?? "", deviceSecret: pairing.deviceSecret)
    }

    var headerFields: [String: String] {
        ["X-Kypost-Device-Id": deviceId, "X-Kypost-Device-Secret": deviceSecret]
    }
}

final class HTTPClient: Sendable {
    /// Injectable transport so clients are unit-testable without a network.
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    /// Transport for bodies of unknown size, capped at `limit` bytes.
    typealias StreamTransport = @Sendable (_ request: URLRequest, _ limit: Int) async throws
        -> (Data, URLResponse)

    /// Cap for attachment downloads — the only path that reads an
    /// attacker-sized body. Comfortably above any mail provider's attachment
    /// limit, far below what would jetsam an iPhone.
    static let maxAttachmentBytes = 64 * 1024 * 1024

    private let transport: Transport
    private let streamTransport: StreamTransport
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    /// No default session on purpose. `URLSession.shared` has no pinning
    /// delegate and a shared disk cache, so a client that silently took it
    /// would reach the relay with neither pin nor redirect checks.
    init(session: URLSession) {
        transport = { try await session.data(for: $0) }
        streamTransport = Self.streamTransport(session: session)
    }

    /// A client over a session whose delegate is `delegate`, with a refused
    /// handshake reported as the reason it was refused rather than as a bare
    /// cancellation. Both seams are wrapped: attachment downloads go through
    /// the streaming transport.
    static func pinned(session: URLSession, delegate: PinnedSessionDelegate) -> HTTPClient {
        let streaming = streamTransport(session: session)
        return HTTPClient(
            transport: { request in
                do {
                    return try await session.data(for: request)
                } catch {
                    throw delegate.mapPinFailure(request, error)
                }
            },
            streamTransport: { request, limit in
                do {
                    return try await streaming(request, limit)
                } catch {
                    throw delegate.mapPinFailure(request, error)
                }
            }
        )
    }

    init(transport: @escaping Transport) {
        self.transport = transport
        streamTransport = Self.cappingStreamTransport(wrapping: transport)
    }

    /// Both seams supplied. The pinned relay client needs this: it wraps every
    /// call to map a pin failure onto `certificateMismatch`, and building it
    /// from `init(transport:)` alone silently left attachment downloads on the
    /// buffering fallback — which is exactly the path the cap exists for.
    init(transport: @escaping Transport, streamTransport: @escaping StreamTransport) {
        self.transport = transport
        self.streamTransport = streamTransport
    }

    /// This client with every request and answer passed by `access`, which stops what has to wait and reads refusals.
    func watched(by access: AccountAccess) -> HTTPClient {
        HTTPClient(
            transport: { [transport] request in
                try await access.admit(request)
                let (body, response) = try await transport(request)
                await access.saw(body, response, for: request)
                return (body, response)
            },
            streamTransport: { [streamTransport] request, limit in
                try await access.admit(request)
                let (body, response) = try await streamTransport(request, limit)
                await access.saw(body, response, for: request)
                return (body, response)
            }
        )
    }

    /// Streams a response and refuses one that exceeds `limit`.
    ///
    /// `session.data(for:)` buffers the whole body before returning, so a size
    /// check there arrives after the memory was already spent. AsyncBytes hands
    /// back the response headers first, which lets an over-sized body be
    /// refused before a byte of it is retained.
    static func streamTransport(session: URLSession) -> StreamTransport {
        { request, limit in
            let (bytes, response) = try await session.bytes(for: request)
            if let http = response as? HTTPURLResponse,
               http.expectedContentLength > Int64(limit) {
                throw NetworkError.responseTooLarge
            }
            var data = Data()
            if let http = response as? HTTPURLResponse, http.expectedContentLength > 0 {
                data.reserveCapacity(Int(min(http.expectedContentLength, Int64(limit))))
            }
            // A chunked response can lie about (or omit) its length, so the
            // running total is enforced too.
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit { throw NetworkError.responseTooLarge }
            }
            return (data, response)
        }
    }

    /// Fallback for a buffering transport (tests): the cap still applies, it
    /// just cannot be enforced before the stub has produced its body.
    static func cappingStreamTransport(wrapping transport: @escaping Transport) -> StreamTransport {
        { request, limit in
            let (data, response) = try await transport(request)
            guard data.count <= limit else { throw NetworkError.responseTooLarge }
            return (data, response)
        }
    }

    // MARK: - Requests

    func get<Response: Decodable>(
        _ type: Response.Type,
        url: URL,
        query: [URLQueryItem] = [],
        headers: [String: String] = [:]
    ) async throws -> Response {
        var request = URLRequest(url: try url.appending(queryOrThrow: query))
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return try await decode(execute(request))
    }

    /// GET returning the raw response body (attachment downloads), capped so
    /// the relay cannot choose how much memory this app allocates.
    func getData(
        url: URL,
        query: [URLQueryItem] = [],
        headers: [String: String] = [:],
        maxBytes: Int = HTTPClient.maxAttachmentBytes
    ) async throws -> Data {
        var request = URLRequest(url: try url.appending(queryOrThrow: query))
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return try await execute(request, streamingUpTo: maxBytes)
    }

    /// - Parameter timeout: this request's idle timeout; the session's
    ///   (60 s) when nil.
    /// - Parameter refusal: reads a non-2xx status and its body before the
    ///   usual mapping, for an endpoint whose refusals differ only by body
    ///   text on a status that otherwise drops it (the reply-threading
    ///   refusals on `/api/mail/send`). Nil keeps the usual error.
    func post<Response: Decodable>(
        _ type: Response.Type,
        url: URL,
        query: [URLQueryItem] = [],
        headers: [String: String] = [:],
        jsonBody: some Encodable,
        timeout: TimeInterval? = nil,
        refusal: ((Int, Data) -> Error?)? = nil
    ) async throws -> Response {
        let request = try jsonRequest(
            method: "POST", url: url, query: query, headers: headers, jsonBody: jsonBody, timeout: timeout
        )
        return try await decode(executeWithStatus(request, refusal: refusal).data)
    }

    func put<Response: Decodable>(
        _ type: Response.Type,
        url: URL,
        query: [URLQueryItem] = [],
        headers: [String: String] = [:],
        jsonBody: some Encodable
    ) async throws -> Response {
        try await send(type, method: "PUT", url: url, query: query, headers: headers, jsonBody: jsonBody)
    }

    /// `post`, plus the 2xx status that answered, for an endpoint where 200
    /// and 202 mean different things (`native/register`: paired or pending).
    func postWithStatus<Response: Decodable>(
        _ type: Response.Type,
        url: URL,
        jsonBody: some Encodable
    ) async throws -> (status: Int, body: Response) {
        let request = try jsonRequest(
            method: "POST", url: url, query: [], headers: [:], jsonBody: jsonBody, timeout: nil
        )
        let (data, status) = try await executeWithStatus(request)
        return (status, try decode(data))
    }

    /// `get`, plus the 2xx status that answered (`native/pairing-status`:
    /// 200 approved, 202 still pending).
    func getWithStatus<Response: Decodable>(
        _ type: Response.Type,
        url: URL,
        headers: [String: String] = [:]
    ) async throws -> (status: Int, body: Response) {
        var request = URLRequest(url: url)
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        let (data, status) = try await executeWithStatus(request)
        return (status, try decode(data))
    }

    /// DELETE with no request body — the relay identifies the target with a
    /// query parameter, not a payload.
    func delete<Response: Decodable>(
        _ type: Response.Type,
        url: URL,
        query: [URLQueryItem] = [],
        headers: [String: String] = [:]
    ) async throws -> Response {
        var request = URLRequest(url: try url.appending(queryOrThrow: query))
        request.httpMethod = "DELETE"
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return try await decode(execute(request))
    }

    // MARK: - Private

    private func send<Response: Decodable>(
        _ type: Response.Type,
        method: String,
        url: URL,
        query: [URLQueryItem],
        headers: [String: String],
        jsonBody: some Encodable,
        timeout: TimeInterval? = nil
    ) async throws -> Response {
        try await decode(execute(jsonRequest(
            method: method, url: url, query: query, headers: headers, jsonBody: jsonBody, timeout: timeout
        )))
    }

    private func jsonRequest(
        method: String,
        url: URL,
        query: [URLQueryItem],
        headers: [String: String],
        jsonBody: some Encodable,
        timeout: TimeInterval?
    ) throws -> URLRequest {
        var request = URLRequest(url: try url.appending(queryOrThrow: query))
        request.httpMethod = method
        if let timeout { request.timeoutInterval = timeout }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        do {
            request.httpBody = try encoder.encode(jsonBody)
        } catch {
            throw NetworkError.decoding(description: "Encoding request body: \(error)")
        }
        return request
    }

    /// `streamingUpTo` routes through the capped streaming transport; nil uses
    /// the buffering one (JSON endpoints, whose bodies the relay's own handlers
    /// bound).
    private func execute(_ request: URLRequest, streamingUpTo limit: Int? = nil) async throws -> Data {
        try await executeWithStatus(request, streamingUpTo: limit).data
    }

    private func executeWithStatus(
        _ request: URLRequest,
        streamingUpTo limit: Int? = nil,
        refusal: ((Int, Data) -> Error?)? = nil
    ) async throws -> (data: Data, status: Int) {
        let data: Data
        let response: URLResponse
        do {
            if let limit {
                (data, response) = try await streamTransport(request, limit)
            } else {
                (data, response) = try await transport(request)
            }
        } catch let error as NetworkError {
            throw error
        } catch {
            throw NetworkError.transport(description: error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw NetworkError.transport(description: "Non-HTTP response")
        }
        if !(200..<300).contains(http.statusCode), let error = refusal?(http.statusCode, data) {
            throw error
        }
        if let error = NetworkError.from(
            statusCode: http.statusCode,
            body: data,
            retryAfter: NetworkError.retryAfterSeconds(from: http)
        ) {
            throw error
        }
        return (data, http.statusCode)
    }

    private func decode<Response: Decodable>(_ data: Data) throws -> Response {
        do {
            return try decoder.decode(Response.self, from: data)
        } catch {
            throw NetworkError.decoding(description: "\(error)")
        }
    }
}

extension URL {
    /// Appends query items, preserving any existing ones.
    func appending(queryOrThrow items: [URLQueryItem]) throws -> URL {
        guard !items.isEmpty else { return self }
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else {
            throw NetworkError.invalidURL
        }
        components.queryItems = (components.queryItems ?? []) + items
        guard let url = components.url else { throw NetworkError.invalidURL }
        return url
    }
}
