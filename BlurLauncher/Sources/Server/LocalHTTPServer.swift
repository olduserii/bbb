import Darwin
import Foundation
import Network
import Observation
import os

struct HTTPServerConfiguration: Sendable, Equatable {
    let rootDirectory: URL
    let port: UInt16
    let allowLAN: Bool
    let enableCrossOriginIsolation: Bool
}

enum HTTPServerState: Sendable, Equatable {
    case stopped
    case starting
    case running
    case failed(String)
}

@Observable
@MainActor
final class LocalHTTPServer {
    private(set) var state: HTTPServerState = .stopped
    private(set) var activeConfiguration: HTTPServerConfiguration?
    private(set) var localWiFiIP: String?

    private var engine: HTTPServerEngine?
    private var shouldBeRunning: Bool = false
    private let logStore: LogStore

    init(logStore: LogStore) {
        self.logStore = logStore
        self.localWiFiIP = Self.detectLocalWiFiIPAddress()
    }

    var isRunning: Bool {
        if case .running = state {
            return true
        }
        return false
    }

    var localBaseURL: URL? {
        guard let port = activeConfiguration?.port else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/")
    }

    var lanBaseURLString: String? {
        guard let config = activeConfiguration, config.allowLAN, let ip = localWiFiIP else {
            return nil
        }
        return "http://\(ip):\(config.port)"
    }

    func refreshNetworkInfo() {
        localWiFiIP = Self.detectLocalWiFiIPAddress()
    }

    func start(configuration: HTTPServerConfiguration) {
        stopInternal(clearIntent: false)

        shouldBeRunning = true
        activeConfiguration = configuration
        state = .starting
        localWiFiIP = Self.detectLocalWiFiIPAddress()

        let resolvedRoot = configuration.rootDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let normalizedConfig = HTTPServerConfiguration(
            rootDirectory: resolvedRoot,
            port: configuration.port,
            allowLAN: configuration.allowLAN,
            enableCrossOriginIsolation: configuration.enableCrossOriginIsolation
        )

        let newEngine = HTTPServerEngine(
            configuration: normalizedConfig,
            onStateChange: { [weak self] newState in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.state = newState
                    switch newState {
                    case .running:
                        let bindHost = normalizedConfig.allowLAN ? "0.0.0.0" : "127.0.0.1"
                        self.logStore.append(
                            level: .info,
                            source: .http,
                            message: "Сервер запущен на \(bindHost):\(normalizedConfig.port)"
                        )
                    case .failed(let message):
                        self.logStore.append(
                            level: .error,
                            source: .http,
                            message: "Ошибка сервера: \(message)"
                        )
                    case .stopped, .starting:
                        break
                    }
                }
            },
            onLog: { [weak self] level, message in
                Task { @MainActor [weak self] in
                    self?.logStore.append(level: level, source: .http, message: message)
                }
            }
        )

        engine = newEngine
        newEngine.start()
    }

    func stop() {
        stopInternal(clearIntent: true)
        logStore.append(level: .info, source: .http, message: "Сервер остановлен")
    }

    func restartIfNeeded(with configuration: HTTPServerConfiguration?) {
        localWiFiIP = Self.detectLocalWiFiIPAddress()
        guard shouldBeRunning else { return }

        let targetConfig = configuration ?? activeConfiguration
        guard let targetConfig else { return }

        let needsRestart: Bool
        switch state {
        case .running:
            needsRestart = (activeConfiguration != targetConfig) || !(engine?.isListenerReady ?? false)
        case .starting:
            needsRestart = activeConfiguration != targetConfig
        case .stopped, .failed:
            needsRestart = true
        }

        if needsRestart {
            logStore.append(
                level: .info,
                source: .http,
                message: "Восстановление HTTP-сервера после возврата в приложение"
            )
            start(configuration: targetConfig)
        }
    }

    private func stopInternal(clearIntent: Bool) {
        if clearIntent {
            shouldBeRunning = false
        }
        engine?.stop()
        engine = nil
        state = .stopped
    }

    nonisolated static func detectLocalWiFiIPAddress() -> String? {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return nil
        }
        defer { freeifaddrs(ifaddrPointer) }

        var fallbackAddress: String?
        var current: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let pointer = current {
            let interface = pointer.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && !isLoopback,
               let addr = interface.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if result == 0 {
                    let ip = hostname.withUnsafeBufferPointer { buffer -> String in
                        guard let base = buffer.baseAddress else { return "" }
                        return String(cString: base)
                    }
                    if !ip.isEmpty {
                        if name == "en0" {
                            return ip
                        }
                        if name.hasPrefix("en") && fallbackAddress == nil {
                            fallbackAddress = ip
                        }
                    }
                }
            }
            current = interface.ifa_next
        }
        return fallbackAddress
    }
}

// MARK: - Background Streaming HTTP Engine (Network.framework)

private final class HTTPServerEngine: @unchecked Sendable {
    private let configuration: HTTPServerConfiguration
    private let onStateChange: @Sendable (HTTPServerState) -> Void
    private let onLog: @Sendable (LogLevel, String) -> Void

    private let listenerQueue = DispatchQueue(
        label: "com.blurlauncher.http.listener",
        qos: .userInitiated
    )
    private let workerQueue = DispatchQueue(
        label: "com.blurlauncher.http.workers",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private var listener: NWListener?
    private let isReadyLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let activeConnectionsLock = OSAllocatedUnfairLock<[ObjectIdentifier: HTTPConnectionHandler]>(initialState: [:])

    var isListenerReady: Bool {
        isReadyLock.withLock { $0 }
    }

    init(
        configuration: HTTPServerConfiguration,
        onStateChange: @escaping @Sendable (HTTPServerState) -> Void,
        onLog: @escaping @Sendable (LogLevel, String) -> Void
    ) {
        self.configuration = configuration
        self.onStateChange = onStateChange
        self.onLog = onLog
    }

    func start() {
        listenerQueue.async { [weak self] in
            self?.startOnListenerQueue()
        }
    }

    func stop() {
        isReadyLock.withLock { $0 = false }

        let handlers = activeConnectionsLock.withLock { dict -> [HTTPConnectionHandler] in
            let all = Array(dict.values)
            dict.removeAll()
            return all
        }
        for handler in handlers {
            handler.cancel()
        }

        listenerQueue.async { [weak self] in
            guard let self else { return }
            self.listener?.stateUpdateHandler = nil
            self.listener?.newConnectionHandler = nil
            self.listener?.cancel()
            self.listener = nil
        }
    }

    private func startOnListenerQueue() {
        guard let nwPort = NWEndpoint.Port(rawValue: configuration.port) else {
            onStateChange(.failed("Некорректный порт: \(configuration.port)"))
            return
        }

        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true

            let createdListener: NWListener
            if configuration.allowLAN {
                createdListener = try NWListener(using: parameters, on: nwPort)
            } else {
                parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
                    host: .ipv4(.loopback),
                    port: nwPort
                )
                createdListener = try NWListener(using: parameters)
            }

            createdListener.stateUpdateHandler = { [weak self] newState in
                guard let self else { return }
                switch newState {
                case .ready:
                    self.isReadyLock.withLock { $0 = true }
                    self.onStateChange(.running)
                case .waiting(let error):
                    self.isReadyLock.withLock { $0 = false }
                    self.onStateChange(.failed("Ожидание сети: \(error.localizedDescription)"))
                case .failed(let error):
                    self.isReadyLock.withLock { $0 = false }
                    self.onStateChange(.failed(error.localizedDescription))
                case .cancelled:
                    self.isReadyLock.withLock { $0 = false }
                default:
                    break
                }
            }

            createdListener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                self.acceptConnection(connection)
            }

            self.listener = createdListener
            createdListener.start(queue: listenerQueue)
        } catch {
            isReadyLock.withLock { $0 = false }
            onStateChange(.failed("Не удалось открыть порт \(configuration.port): \(error.localizedDescription)"))
        }
    }

    private func acceptConnection(_ connection: NWConnection) {
        let handler = HTTPConnectionHandler(
            connection: connection,
            configuration: configuration,
            workerQueue: workerQueue,
            onLog: onLog
        ) { [weak self] finishedHandler in
            guard let self else { return }
            let identifier = ObjectIdentifier(finishedHandler)
            self.activeConnectionsLock.withLock { dict in
                dict.removeValue(forKey: identifier)
            }
        }

        let identifier = ObjectIdentifier(handler)
        activeConnectionsLock.withLock { dict in
            dict[identifier] = handler
        }

        handler.start()
    }
}

// MARK: - Per-Connection Streaming Handler

private struct ParsedHTTPRequest: Sendable {
    let method: String
    let rawTarget: String
    let headers: [String: String]
}

private enum RangeParseResult: Sendable {
    case none
    case valid(start: UInt64, end: UInt64)
    case unsatisfiable
}

private final class HTTPConnectionHandler: @unchecked Sendable {
    private static let chunkSize = 128 * 1024 // 128 KB streaming buffer
    private static let maxHeaderBytes = 64 * 1024
    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

    private let connection: NWConnection
    private let configuration: HTTPServerConfiguration
    private let connectionQueue: DispatchQueue
    private let onLog: @Sendable (LogLevel, String) -> Void
    private let onComplete: @Sendable (HTTPConnectionHandler) -> Void

    private var isClosedFlag = false
    private var fileHandle: FileHandle?
    private var requestBuffer = Data()
    private var remainingBytes: UInt64 = 0

    init(
        connection: NWConnection,
        configuration: HTTPServerConfiguration,
        workerQueue: DispatchQueue,
        onLog: @escaping @Sendable (LogLevel, String) -> Void,
        onComplete: @escaping @Sendable (HTTPConnectionHandler) -> Void
    ) {
        self.connection = connection
        self.configuration = configuration
        self.connectionQueue = DispatchQueue(
            label: "com.blurlauncher.http.connection",
            qos: .userInitiated,
            target: workerQueue
        )
        self.onLog = onLog
        self.onComplete = onComplete
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.finish()
            default:
                break
            }
        }
        connection.start(queue: connectionQueue)
        connectionQueue.async { [weak self] in
            self?.receiveRequestHeaders()
        }
    }

    func cancel() {
        connectionQueue.async { [weak self] in
            self?.finish()
        }
    }

    private func isClosed() -> Bool {
        isClosedFlag
    }

    private func finish() {
        guard !isClosedFlag else { return }
        isClosedFlag = true

        if let handleToClose = fileHandle {
            fileHandle = nil
            try? handleToClose.close()
        }

        connection.stateUpdateHandler = nil
        connection.cancel()
        onComplete(self)
    }

    private func receiveRequestHeaders() {
        guard !isClosed() else { return }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed() else { return }

            if error != nil {
                self.finish()
                return
            }

            if let data, !data.isEmpty {
                self.requestBuffer.append(data)
            }

            if let delimiterRange = self.requestBuffer.range(of: Self.headerDelimiter) {
                let headerData = self.requestBuffer.subdata(in: self.requestBuffer.startIndex..<delimiterRange.lowerBound)
                self.requestBuffer.removeAll(keepingCapacity: false)
                self.handleHeaderData(headerData)
                return
            }

            if self.requestBuffer.count > Self.maxHeaderBytes {
                self.sendSimpleResponse(status: 431, reason: "Request Header Fields Too Large", body: "Headers too large")
                return
            }

            if isComplete {
                self.finish()
                return
            }

            self.receiveRequestHeaders()
        }
    }

    private func handleHeaderData(_ headerData: Data) {
        guard let request = parseRequest(from: headerData) else {
            onLog(.warning, "HTTP 400: Некорректный HTTP-запрос")
            sendSimpleResponse(status: 400, reason: "Bad Request", body: "400 Bad Request")
            return
        }

        let method = request.method.uppercased()

        if method == "OPTIONS" {
            sendOptionsResponse()
            return
        }

        guard method == "GET" || method == "HEAD" else {
            onLog(.warning, "HTTP 405: \(method) \(request.rawTarget)")
            sendSimpleResponse(status: 405, reason: "Method Not Allowed", body: "405 Method Not Allowed")
            return
        }

        guard let resolvedFileURL = resolveFileURL(for: request.rawTarget) else {
            onLog(.warning, "HTTP 403: Заблокирован путь \(request.rawTarget)")
            sendSimpleResponse(status: 403, reason: "Forbidden", body: "403 Forbidden")
            return
        }

        var isDirectory: ObjCBool = false
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: resolvedFileURL.path, isDirectory: &isDirectory) else {
            onLog(.error, "HTTP 404: \(request.rawTarget)")
            sendSimpleResponse(status: 404, reason: "Not Found", body: "404 Not Found")
            return
        }

        let targetFileURL: URL
        if isDirectory.boolValue {
            let indexURL = resolvedFileURL.appendingPathComponent("index.html")
            var indexIsDir: ObjCBool = false
            guard fileManager.fileExists(atPath: indexURL.path, isDirectory: &indexIsDir), !indexIsDir.boolValue else {
                onLog(.error, "HTTP 404: \(request.rawTarget) (index.html не найден)")
                sendSimpleResponse(status: 404, reason: "Not Found", body: "404 Not Found")
                return
            }
            targetFileURL = indexURL
        } else {
            targetFileURL = resolvedFileURL
        }

        let fileSize: UInt64
        do {
            let attributes = try fileManager.attributesOfItem(atPath: targetFileURL.path)
            if let sizeNumber = attributes[.size] as? NSNumber {
                fileSize = sizeNumber.uint64Value
            } else {
                fileSize = 0
            }
        } catch {
            onLog(.error, "HTTP 500: Ошибка чтения атрибутов \(request.rawTarget): \(error.localizedDescription)")
            sendSimpleResponse(status: 500, reason: "Internal Server Error", body: "500 Internal Server Error")
            return
        }

        let rangeResult = parseRangeHeader(request.headers["range"], fileSize: fileSize)
        let mimeType = MIMETypes.mimeType(for: targetFileURL)

        switch rangeResult {
        case .unsatisfiable:
            onLog(.warning, "HTTP 416: Недопустимый Range для \(request.rawTarget)")
            sendRangeNotSatisfiable(fileSize: fileSize)
            return

        case .none:
            let headerBytes = buildResponseHeaders(
                status: 200,
                reason: "OK",
                contentType: mimeType,
                contentLength: fileSize,
                contentRange: nil
            )
            if method == "HEAD" || fileSize == 0 {
                sendHeadersOnlyAndClose(headerBytes)
            } else {
                streamFile(at: targetFileURL, startOffset: 0, length: fileSize, headerData: headerBytes)
            }

        case .valid(let start, let end):
            let length = end - start + 1
            let contentRange = "bytes \(start)-\(end)/\(fileSize)"
            let headerBytes = buildResponseHeaders(
                status: 206,
                reason: "Partial Content",
                contentType: mimeType,
                contentLength: length,
                contentRange: contentRange
            )
            if method == "HEAD" {
                sendHeadersOnlyAndClose(headerBytes)
            } else {
                streamFile(at: targetFileURL, startOffset: start, length: length, headerData: headerBytes)
            }
        }
    }

    private func parseRequest(from headerData: Data) -> ParsedHTTPRequest? {
        guard let headerString = String(data: headerData, encoding: .utf8)
            ?? String(data: headerData, encoding: .isoLatin1) else {
            return nil
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return nil
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            return nil
        }

        let method = String(parts[0])
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            let key = line[..<colonIndex].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        return ParsedHTTPRequest(method: method, rawTarget: rawTarget, headers: headers)
    }

    private func resolveFileURL(for rawTarget: String) -> URL? {
        // Strip query string (?...) and fragment (#...)
        let withoutFragment = rawTarget.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawTarget
        let rawPath = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? withoutFragment

        guard let decodedPath = rawPath.removingPercentEncoding else {
            return nil
        }

        if decodedPath.contains("\0") {
            return nil
        }

        let trimmed = decodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty {
            return configuration.rootDirectory.appendingPathComponent("index.html")
        }

        let pathComponents = trimmed.split(separator: "/").map(String.init)
        for component in pathComponents {
            if component == ".." || component == "." {
                return nil
            }
        }

        var candidate = configuration.rootDirectory
        for component in pathComponents {
            candidate.appendPathComponent(component)
        }

        let canonicalRoot = configuration.rootDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalCandidate = candidate.standardizedFileURL.resolvingSymlinksInPath().path

        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        guard canonicalCandidate == canonicalRoot || canonicalCandidate.hasPrefix(rootPrefix) else {
            return nil
        }

        return URL(fileURLWithPath: canonicalCandidate)
    }

    private func parseRangeHeader(_ headerValue: String?, fileSize: UInt64) -> RangeParseResult {
        guard let rawValue = headerValue?.trimmingCharacters(in: .whitespaces), !rawValue.isEmpty else {
            return .none
        }

        guard fileSize > 0 else {
            return .unsatisfiable
        }

        guard rawValue.lowercased().hasPrefix("bytes=") else {
            return .unsatisfiable
        }

        let specList = String(rawValue.dropFirst(6))
        // Handle first byte range specification (standard single-range streaming)
        guard let firstSpec = specList.split(separator: ",", maxSplits: 1).first else {
            return .unsatisfiable
        }

        let spec = firstSpec.trimmingCharacters(in: .whitespaces)
        guard let dashIndex = spec.firstIndex(of: "-") else {
            return .unsatisfiable
        }

        let startPart = String(spec[..<dashIndex]).trimmingCharacters(in: .whitespaces)
        let endPart = String(spec[spec.index(after: dashIndex)...]).trimmingCharacters(in: .whitespaces)

        if startPart.isEmpty {
            // Suffix byte range: bytes=-500
            guard let suffixLength = UInt64(endPart), suffixLength > 0 else {
                return .unsatisfiable
            }
            if suffixLength >= fileSize {
                return .valid(start: 0, end: fileSize - 1)
            }
            return .valid(start: fileSize - suffixLength, end: fileSize - 1)
        }

        guard let start = UInt64(startPart), start < fileSize else {
            return .unsatisfiable
        }

        if endPart.isEmpty {
            // Open-ended range: bytes=1024-
            return .valid(start: start, end: fileSize - 1)
        }

        guard let requestedEnd = UInt64(endPart), requestedEnd >= start else {
            return .unsatisfiable
        }

        let clampedEnd = min(requestedEnd, fileSize - 1)
        return .valid(start: start, end: clampedEnd)
    }

    private func buildResponseHeaders(
        status: Int,
        reason: String,
        contentType: String,
        contentLength: UInt64,
        contentRange: String?
    ) -> Data {
        var lines: [String] = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: \(contentType)",
            "Content-Length: \(contentLength)",
            "Accept-Ranges: bytes",
            "Access-Control-Allow-Origin: *",
            "Cache-Control: no-cache",
            "Connection: close"
        ]

        if let contentRange {
            lines.append("Content-Range: \(contentRange)")
        }

        if configuration.enableCrossOriginIsolation {
            lines.append("Cross-Origin-Opener-Policy: same-origin")
            lines.append("Cross-Origin-Embedder-Policy: require-corp")
            lines.append("Cross-Origin-Resource-Policy: cross-origin")
        }

        let headerText = lines.joined(separator: "\r\n") + "\r\n\r\n"
        return Data(headerText.utf8)
    }

    private func sendOptionsResponse() {
        var lines: [String] = [
            "HTTP/1.1 204 No Content",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, HEAD, OPTIONS",
            "Access-Control-Allow-Headers: Range, Content-Type",
            "Cache-Control: no-cache",
            "Connection: close"
        ]

        if configuration.enableCrossOriginIsolation {
            lines.append("Cross-Origin-Opener-Policy: same-origin")
            lines.append("Cross-Origin-Embedder-Policy: require-corp")
            lines.append("Cross-Origin-Resource-Policy: cross-origin")
        }

        let data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        sendHeadersOnlyAndClose(data)
    }

    private func sendRangeNotSatisfiable(fileSize: UInt64) {
        let headerData = buildResponseHeaders(
            status: 416,
            reason: "Range Not Satisfiable",
            contentType: "text/plain; charset=utf-8",
            contentLength: 0,
            contentRange: "bytes */\(fileSize)"
        )
        sendHeadersOnlyAndClose(headerData)
    }

    private func sendSimpleResponse(status: Int, reason: String, body: String) {
        let bodyData = Data(body.utf8)
        var responseData = buildResponseHeaders(
            status: status,
            reason: reason,
            contentType: "text/plain; charset=utf-8",
            contentLength: UInt64(bodyData.count),
            contentRange: nil
        )
        responseData.append(bodyData)
        sendHeadersOnlyAndClose(responseData)
    }

    private func sendHeadersOnlyAndClose(_ data: Data) {
        guard !isClosed() else { return }
        connection.send(
            content: data,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] _ in
                self?.finish()
            }
        )
    }

    private func streamFile(at fileURL: URL, startOffset: UInt64, length: UInt64, headerData: Data) {
        guard !isClosed() else { return }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
            if startOffset > 0 {
                try handle.seek(toOffset: startOffset)
            }
        } catch {
            onLog(.error, "HTTP 500: Не удалось открыть файл \(fileURL.lastPathComponent): \(error.localizedDescription)")
            sendSimpleResponse(status: 500, reason: "Internal Server Error", body: "500 Internal Server Error")
            return
        }

        guard !isClosed() else {
            try? handle.close()
            return
        }

        fileHandle = handle
        remainingBytes = length

        connection.send(
            content: headerData,
            contentContext: .defaultMessage,
            isComplete: false,
            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil || self.isClosed() {
                    self.finish()
                    return
                }
                self.sendNextFileChunk()
            }
        )
    }

    private func sendNextFileChunk() {
        guard !isClosed() else { return }

        guard remainingBytes > 0 else {
            finish()
            return
        }

        guard let handle = fileHandle else {
            finish()
            return
        }

        let bytesToRead = Int(min(UInt64(Self.chunkSize), remainingBytes))
        var readChunk: Data?
        var readFailed = false

        autoreleasepool {
            do {
                readChunk = try handle.read(upToCount: bytesToRead)
            } catch {
                readFailed = true
            }
        }

        if readFailed {
            finish()
            return
        }

        guard let chunk = readChunk, !chunk.isEmpty else {
            finish()
            return
        }

        remainingBytes -= UInt64(chunk.count)
        let isFinalChunk = (remainingBytes == 0)

        connection.send(
            content: chunk,
            contentContext: isFinalChunk ? .finalMessage : .defaultMessage,
            isComplete: isFinalChunk,
            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil || isFinalChunk || self.isClosed() {
                    self.finish()
                    return
                }
                self.sendNextFileChunk()
            }
        )
    }
}
