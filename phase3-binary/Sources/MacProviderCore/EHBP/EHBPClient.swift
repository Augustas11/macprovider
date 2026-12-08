import Foundation

/// Pull-based request body source for streaming encryption.
public typealias EHBPRequestBodySource = () throws -> Data?

/// Streaming EHBP HTTP client for making encrypted OpenAI/HTTP requests on macOS.
public final class EHBPClient: @unchecked Sendable {
    public let identity: EHBPIdentity
    public let baseURL: String
    private let session: URLSession
    private let tokenLock = NSLock()
    private var _lastSessionRecoveryToken: EHBPSessionRecoveryToken?
    private var requestGeneration: UInt64 = 0

    private static let passThroughChunkSize = 16 * 1024
    private static let bodylessSuccessStatuses: Set<Int> = [204, 205]

    public static let reservedRequestHeaders: Set<String> = [
        "content-length", "transfer-encoding", "host",
        EHBPProtocol.encapsulatedKeyHeader.lowercased(),
        EHBPProtocol.responseNonceHeader.lowercased(),
    ]

    public init(baseURL: String, publicKey: Data, session: URLSession = .shared) throws {
        self.identity = try EHBPIdentity(publicKeyBytes: publicKey)
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.session = session
    }

    public init(baseURL: String, config: Data, session: URLSession = .shared) throws {
        self.identity = try EHBPIdentity(config: config)
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.session = session
    }

    public init(baseURL: String, identity: EHBPIdentity, session: URLSession = .shared) {
        self.identity = identity
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.session = session
    }

    /// Discovers the server's RFC 9458 key configuration from `/.well-known/hpke-keys` (bounded & origin-verified).
    public static func discover(
        baseURL: String,
        keysPath: String = EHBPProtocol.keysPath,
        timeoutInterval: TimeInterval = 10,
        session: URLSession = .shared
    ) async throws -> EHBPClient {
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        let url = try resolveOriginURL(baseURL: trimmedBase, path: keysPath)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = timeoutInterval

        let (data, response) = try await session.data(for: req, delegate: SameOriginRedirectGuard(origin: url))
        guard let httpResp = response as? HTTPURLResponse else {
            throw EHBPError.network("expected HTTP response from key discovery")
        }
        guard httpResp.statusCode == 200 else {
            throw EHBPError(.invalidKeyConfig, "key discovery returned HTTP \(httpResp.statusCode)")
        }
        let ct = (httpResp.value(forHTTPHeaderField: "Content-Type") ?? "")
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard ct == EHBPProtocol.keysMediaType else {
            throw EHBPError(.invalidKeyConfig, "invalid key config content type: \(ct ?? "")")
        }
        guard data.count <= EHBPProtocol.maxDiscoveryBytes else {
            throw EHBPError(.invalidKeyConfig, "key discovery body exceeded size limit")
        }
        return try EHBPClient(baseURL: trimmedBase, config: data, session: session)
    }

    public func getSessionRecoveryToken() throws -> EHBPSessionRecoveryToken {
        tokenLock.lock()
        let token = _lastSessionRecoveryToken
        tokenLock.unlock()
        guard let token else {
            throw EHBPError(.invalidInput, "no session recovery token available")
        }
        return token
    }

    public func request(
        method: String,
        path: String,
        headers: [String: String] = [:],
        timeoutInterval: TimeInterval? = nil,
        body: Data?
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        try await executeRequest(
            method: method, path: path, headers: headers,
            timeoutInterval: timeoutInterval, body: .data(body)
        )
    }

    public func requestStream(
        method: String,
        path: String,
        headers: [String: String] = [:],
        timeoutInterval: TimeInterval? = nil,
        body: Data?
    ) async throws -> (stream: AsyncThrowingStream<Data, Error>, response: HTTPURLResponse) {
        try await executeStream(
            method: method, path: path, headers: headers,
            timeoutInterval: timeoutInterval, body: .data(body)
        )
    }

    public func requestStream(
        method: String,
        path: String,
        headers: [String: String] = [:],
        timeoutInterval: TimeInterval? = nil,
        bodySource: @escaping EHBPRequestBodySource
    ) async throws -> (stream: AsyncThrowingStream<Data, Error>, response: HTTPURLResponse) {
        try await executeStream(
            method: method, path: path, headers: headers,
            timeoutInterval: timeoutInterval, body: .source(bodySource)
        )
    }

    private enum RequestBody {
        case data(Data?)
        case source(EHBPRequestBodySource)
    }

    private struct PreparedRequest {
        let request: URLRequest
        let generation: UInt64
        let context: EHBPRequestContext?
        let token: EHBPSessionRecoveryToken?
        let spool: URL?

        func cleanup() {
            if let spool { try? FileManager.default.removeItem(at: spool) }
        }
    }

    func resolveURL(_ path: String) throws -> URL {
        try Self.resolveOriginURL(baseURL: baseURL, path: path)
    }

    static func resolveOriginURL(baseURL: String, path: String) throws -> URL {
        guard let base = URLComponents(string: baseURL),
              let scheme = base.scheme, let host = base.host,
              (scheme.lowercased() == "http" || scheme.lowercased() == "https"),
              base.user == nil, base.password == nil,
              let resolvedBaseURL = base.url else {
            throw EHBPError(.invalidInput, "base URL must be an HTTP origin without credentials: \(baseURL)")
        }
        guard let url = URL(string: path, relativeTo: resolvedBaseURL)?.absoluteURL,
              let resolved = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw EHBPError(.invalidInput, "invalid URL: \(path)")
        }
        guard resolved.user == nil, resolved.password == nil else {
            throw EHBPError(.invalidInput, "request URL must not include credentials")
        }
        guard resolved.scheme?.lowercased() == scheme.lowercased(),
              resolved.host?.lowercased() == host.lowercased(),
              effectivePort(resolved) == effectivePort(base) else {
            throw EHBPError(.invalidInput, "request URL must match configured origin: \(scheme)://\(host)")
        }
        return url
    }

    private static func effectivePort(_ components: URLComponents) -> Int {
        if let port = components.port { return port }
        return components.scheme?.lowercased() == "https" ? 443 : 80
    }

    static func callerHeaders(_ headers: [String: String]) throws -> [String: String] {
        for name in headers.keys where reservedRequestHeaders.contains(name.lowercased()) {
            throw EHBPError(.invalidInput, "reserved request header cannot be set by callers: \(name)")
        }
        return headers
    }

    private func prepareRequest(
        method: String,
        path: String,
        headers: [String: String],
        timeoutInterval: TimeInterval?,
        body: RequestBody
    ) throws -> PreparedRequest {
        let url = try resolveURL(path)
        let generation = beginRequest()

        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeoutInterval { request.timeoutInterval = timeoutInterval }

        for (key, value) in try Self.callerHeaders(headers) {
            request.setValue(value, forHTTPHeaderField: key)
        }

        var requestContext: EHBPRequestContext?
        var token: EHBPSessionRecoveryToken?
        var spool: URL?

        switch body {
        case .data(let data):
            if let data, !data.isEmpty {
                let (encryptedBody, context) = try identity.encryptRequest(body: data)
                requestContext = context
                token = try ehbpExtractSessionRecoveryToken(context: context)
                request.httpBody = encryptedBody
            }
        case .source(let next):
            let encryptor = try identity.makeRequestEncryptor()
            let candidate = try ehbpExtractSessionRecoveryToken(context: encryptor.context)
            var first = try next()
            while let chunk = first, chunk.isEmpty { first = try next() }
            if let first {
                requestContext = encryptor.context
                token = candidate
                spool = try Self.spoolEncrypted(first: first, then: next, with: encryptor)
                request.httpBodyStream = InputStream(url: spool!)
            }
        }

        if let context = requestContext {
            request.setValue(
                context.requestEnc.ehbpHexString,
                forHTTPHeaderField: EHBPProtocol.encapsulatedKeyHeader
            )
        }

        return PreparedRequest(
            request: request,
            generation: generation,
            context: requestContext,
            token: token,
            spool: spool
        )
    }

    private static func spoolEncrypted(
        first: Data,
        then next: EHBPRequestBodySource,
        with encryptor: EHBPRequestEncryptor
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ehbp-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let handle = FileHandle(forWritingAtPath: url.path) else {
            throw EHBPError.network("cannot create upload spool file")
        }
        defer { try? handle.close() }
        do {
            var chunk: Data? = first
            while let current = chunk {
                for start in stride(from: current.startIndex, to: current.endIndex, by: EHBPRequestEncryptor.frameSize) {
                    let end = min(start + EHBPRequestEncryptor.frameSize, current.endIndex)
                    try handle.write(contentsOf: try encryptor.seal(current[start..<end]))
                }
                chunk = try next()
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return url
    }

    private func executeRequest(
        method: String,
        path: String,
        headers: [String: String],
        timeoutInterval: TimeInterval?,
        body: RequestBody
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        let prepared = try prepareRequest(
            method: method, path: path, headers: headers,
            timeoutInterval: timeoutInterval, body: body
        )
        defer { prepared.cleanup() }
        let (request, generation, requestContext, token) =
            (prepared.request, prepared.generation, prepared.context, prepared.token)
        if let token { publishToken(token, for: generation) }
        defer { clearToken(for: generation) }

        let (data, response) = try await session.data(
            for: request,
            delegate: requestContext == nil ? nil : RedirectRefusal()
        )
        guard let httpResponse = response as? HTTPURLResponse else {
            throw EHBPError.network("expected HTTP response")
        }
        if let mismatch = Self.keyConfigMismatch(httpResponse, body: data) {
            throw mismatch
        }
        guard let responseNonceHex = try Self.responseNonceHex(
            from: httpResponse,
            requestWasEncrypted: requestContext != nil
        ) else {
            return (data, httpResponse)
        }
        let responseNonce = try parseResponseNonce(responseNonceHex)
        let decryptedData = try ehbpDecryptResponseBody(
            token: token!,
            responseNonce: responseNonce,
            encryptedData: data,
            requireFrame: httpResponse.statusCode < 400,
            requireFinalFrame: httpResponse.statusCode < 400
        )
        return (decryptedData, Self.sanitizedResponse(httpResponse))
    }

    private func executeStream(
        method: String,
        path: String,
        headers: [String: String],
        timeoutInterval: TimeInterval?,
        body: RequestBody
    ) async throws -> (stream: AsyncThrowingStream<Data, Error>, response: HTTPURLResponse) {
        let prepared = try prepareRequest(
            method: method, path: path, headers: headers,
            timeoutInterval: timeoutInterval, body: body
        )
        let (request, generation, requestContext, token) =
            (prepared.request, prepared.generation, prepared.context, prepared.token)
        if let token { publishToken(token, for: generation) }

        let (asyncBytes, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (asyncBytes, response) = try await session.bytes(
                for: request,
                delegate: requestContext == nil ? nil : RedirectRefusal()
            )
        } catch {
            prepared.cleanup()
            clearToken(for: generation)
            throw error
        }
        prepared.cleanup()

        guard let httpResponse = response as? HTTPURLResponse else {
            clearToken(for: generation)
            throw EHBPError.network("expected HTTP response")
        }
        var iterator = asyncBytes.makeAsyncIterator()
        var prefetched = Data()
        let responseNonceHex: String?
        do {
            if Self.mayBeKeyConfigMismatch(httpResponse) {
                while prefetched.count <= EHBPProtocol.maxProblemDetailsBytes,
                      let byte = try await iterator.next() {
                    prefetched.append(byte)
                }
                if let mismatch = Self.keyConfigMismatch(httpResponse, body: prefetched) {
                    throw mismatch
                }
            }
            responseNonceHex = try Self.responseNonceHex(
                from: httpResponse,
                requestWasEncrypted: requestContext != nil
            )
        } catch {
            asyncBytes.task.cancel()
            clearToken(for: generation)
            throw error
        }

        guard let responseNonceHex else {
            clearToken(for: generation)
            let chunker = PullDrivenByteChunker(
                iterator: iterator,
                prefix: prefetched,
                chunkSize: Self.passThroughChunkSize,
                onFailure: { self.clearToken(for: generation) },
                onCancel: { asyncBytes.task.cancel() }
            )
            let lifetime = StreamCancellation { asyncBytes.task.cancel() }
            let stream = AsyncThrowingStream<Data, Error>(unfolding: {
                _ = lifetime
                return try await chunker.next()
            })
            return (stream, httpResponse)
        }

        var decryptorState: EHBPResponseDecryptor
        do {
            decryptorState = try token!.makeResponseDecryptor(
                responseNonce: try parseResponseNonce(responseNonceHex)
            )
        } catch {
            asyncBytes.task.cancel()
            clearToken(for: generation)
            throw error
        }
        decryptorState.requiresFrame = httpResponse.statusCode < 400
        decryptorState.requiresFinalFrame = httpResponse.statusCode < 400

        let actor = PullDrivenResponseDecryptor(
            iterator: iterator,
            decryptor: decryptorState,
            onComplete: { self.clearToken(for: generation) },
            onFailure: { self.clearToken(for: generation) },
            onCancel: { asyncBytes.task.cancel() }
        )
        let lifetime = StreamCancellation { asyncBytes.task.cancel() }
        let stream = AsyncThrowingStream<Data, Error>(unfolding: {
            _ = lifetime
            return try await actor.next()
        })
        return (stream, Self.sanitizedResponse(httpResponse))
    }

    static func mayBeKeyConfigMismatch(_ response: HTTPURLResponse) -> Bool {
        guard response.statusCode == 422,
              response.value(forHTTPHeaderField: EHBPProtocol.responseNonceHeader) == nil,
              let ct = response.value(forHTTPHeaderField: "Content-Type"),
              let mediaType = ct.split(separator: ";", maxSplits: 1).first else {
            return false
        }
        return mediaType.trimmingCharacters(in: .whitespaces).lowercased() == EHBPProtocol.problemJSONMediaType
    }

    static func keyConfigMismatch(_ response: HTTPURLResponse, body: Data) -> EHBPError? {
        guard mayBeKeyConfigMismatch(response),
              body.count <= EHBPProtocol.maxProblemDetailsBytes,
              let problem = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              problem["type"] as? String == EHBPProtocol.keyConfigProblemType else {
            return nil
        }
        let title = problem["title"] as? String ?? ""
        return EHBPError(.keyConfigMismatch, title.isEmpty ? "stale client key configuration" : title)
    }

    private static func responseNonceHex(
        from response: HTTPURLResponse,
        requestWasEncrypted: Bool
    ) throws -> String? {
        guard requestWasEncrypted else { return nil }
        guard !(300..<400).contains(response.statusCode) else {
            throw EHBPError(.unexpectedRedirect, "status \(response.statusCode) in response to encrypted request")
        }
        if let nonce = response.value(forHTTPHeaderField: EHBPProtocol.responseNonceHeader) {
            guard !bodylessSuccessStatuses.contains(response.statusCode) else {
                throw EHBPError(.framingTruncated, "status \(response.statusCode) cannot carry an authenticated chunk")
            }
            return nonce
        }
        guard response.statusCode >= 400 else {
            throw EHBPError(.missingResponseNonce, "missing \(EHBPProtocol.responseNonceHeader) header")
        }
        return nil
    }

    private static func sanitizedResponse(_ response: HTTPURLResponse) -> HTTPURLResponse {
        var headers: [String: String] = [:]
        for (name, value) in response.allHeaderFields {
            guard let name = name as? String, let value = value as? String else { continue }
            let lowered = name.lowercased()
            if lowered == "content-length" || lowered == "transfer-encoding" { continue }
            headers[name] = value
        }
        guard let url = response.url,
              let sanitized = HTTPURLResponse(
                  url: url,
                  statusCode: response.statusCode,
                  httpVersion: nil,
                  headerFields: headers
              ) else {
            return response
        }
        return sanitized
    }

    private func beginRequest() -> UInt64 {
        tokenLock.lock()
        requestGeneration &+= 1
        let gen = requestGeneration
        _lastSessionRecoveryToken = nil
        tokenLock.unlock()
        return gen
    }

    private func publishToken(_ token: EHBPSessionRecoveryToken, for generation: UInt64) {
        tokenLock.lock()
        if requestGeneration == generation {
            _lastSessionRecoveryToken = token
        }
        tokenLock.unlock()
    }

    private func clearToken(for generation: UInt64) {
        tokenLock.lock()
        if requestGeneration == generation {
            _lastSessionRecoveryToken = nil
        }
        tokenLock.unlock()
    }
}

private func parseResponseNonce(_ hex: String) throws -> Data {
    guard let nonce = Data(ehbpHex: hex) else {
        throw EHBPError(.invalidResponseNonce, "invalid response nonce hex")
    }
    guard nonce.count == EHBPConstants.responseNonceLength else {
        throw EHBPError(.invalidResponseNonce, "response nonce must be \(EHBPConstants.responseNonceLength) bytes, got \(nonce.count)")
    }
    return nonce
}

private final class RedirectRefusal: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private final class SameOriginRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let origin: URL

    init(origin: URL) {
        self.origin = origin
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
              nextURL.scheme?.lowercased() == origin.scheme?.lowercased(),
              nextURL.host?.lowercased() == origin.host?.lowercased(),
              nextURL.port == origin.port else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private actor PullDrivenByteChunker<Iterator: AsyncIteratorProtocol & Sendable>
where Iterator.Element == UInt8 {
    private var iterator: Iterator
    private var prefix: Data
    private let chunkSize: Int
    private let onFailure: @Sendable () -> Void
    private let onCancel: @Sendable () -> Void
    private var isReading = false

    init(
        iterator: Iterator,
        prefix: Data = Data(),
        chunkSize: Int,
        onFailure: @escaping @Sendable () -> Void = {},
        onCancel: @escaping @Sendable () -> Void = {}
    ) {
        self.iterator = iterator
        self.prefix = prefix
        self.chunkSize = chunkSize
        self.onFailure = onFailure
        self.onCancel = onCancel
    }

    func next() async throws -> Data? {
        guard !isReading else {
            throw EHBPError(.invalidInput, "concurrent stream iteration is unsupported")
        }
        isReading = true
        defer { isReading = false }

        if !prefix.isEmpty {
            defer { prefix = Data() }
            return prefix
        }
        do {
            let cancel = onCancel
            return try await withTaskCancellationHandler {
                var iter = self.iterator
                var chunk = Data(capacity: chunkSize)
                while chunk.count < chunkSize {
                    guard let byte = try await iter.next() else {
                        self.iterator = iter
                        return chunk.isEmpty ? nil : chunk
                    }
                    chunk.append(byte)
                }
                self.iterator = iter
                return chunk
            } onCancel: {
                cancel()
            }
        } catch {
            onFailure()
            throw error
        }
    }
}

private actor PullDrivenResponseDecryptor<Iterator: AsyncIteratorProtocol & Sendable>
where Iterator.Element == UInt8 {
    private var iterator: Iterator
    private var decryptor: EHBPResponseDecryptor
    private let onComplete: @Sendable () -> Void
    private let onFailure: @Sendable () -> Void
    private let onCancel: @Sendable () -> Void
    private var isReading = false
    private var isFinished = false

    init(
        iterator: Iterator,
        decryptor: EHBPResponseDecryptor,
        onComplete: @escaping @Sendable () -> Void = {},
        onFailure: @escaping @Sendable () -> Void = {},
        onCancel: @escaping @Sendable () -> Void = {}
    ) {
        self.iterator = iterator
        self.decryptor = decryptor
        self.onComplete = onComplete
        self.onFailure = onFailure
        self.onCancel = onCancel
    }

    func next() async throws -> Data? {
        guard !isFinished else { return nil }
        guard !isReading else {
            throw EHBPError(.invalidInput, "concurrent stream iteration is unsupported")
        }
        isReading = true
        defer { isReading = false }

        do {
            let cancel = onCancel
            return try await withTaskCancellationHandler {
                var iter = self.iterator
                var dec = self.decryptor
                while let byte = try await iter.next() {
                    if let plaintext = try dec.push(byte) {
                        self.iterator = iter
                        self.decryptor = dec
                        return plaintext
                    }
                }
                try dec.finish()
                self.iterator = iter
                self.decryptor = dec
                self.isFinished = true
                self.onComplete()
                return nil
            } onCancel: {
                cancel()
            }
        } catch {
            if !Task.isCancelled {
                onFailure()
            }
            throw error
        }
    }
}

private final class StreamCancellation: @unchecked Sendable {
    private let cancel: @Sendable () -> Void

    init(_ cancel: @escaping @Sendable () -> Void) {
        self.cancel = cancel
    }

    deinit {
        cancel()
    }
}
