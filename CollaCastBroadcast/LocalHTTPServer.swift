import Foundation
import Network

/// Lightweight Network.framework HTTP/1.1 keep-alive server supporting LL-HLS blocking playlist reload
/// (`_HLS_msn`, `_HLS_part`), partial preload hints (`part_*.m4s`), Byte-Range requests (`206 Partial Content`),
/// and live crop configuration endpoints.
final class LocalHTTPServer: @unchecked Sendable {
    private let requestedPort: UInt16
    private let store: HLSMemoryStore
    private let queue = DispatchQueue(label: "com.collacast.http", qos: .userInitiated)
    private var listener: NWListener?
    private let stateLock = NSLock()
    private var resolvedPort: UInt16
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    var requestLogger: ((String) -> Void)?

    var actualPort: UInt16 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return resolvedPort
    }

    init(port: UInt16 = CropConfiguration.defaultPort, store: HLSMemoryStore) {
        self.requestedPort = port
        self.resolvedPort = port
        self.store = store
    }

    func start(waitUntilReady timeoutSeconds: Double = 2.0) throws {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options
        tcpOptions?.noDelay = true

        let newListener: NWListener
        if requestedPort == 0 {
            newListener = try NWListener(using: params)
        } else {
            guard let nwPort = NWEndpoint.Port(rawValue: requestedPort) else {
                throw NSError(domain: "CollaCastHTTP", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid port"])
            }
            newListener = try NWListener(using: params, on: nwPort)
        }

        let readySem = DispatchSemaphore(value: 0)
        var startError: Error?

        newListener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if let p = newListener.port?.rawValue {
                    self?.stateLock.lock()
                    self?.resolvedPort = p
                    self?.stateLock.unlock()
                }
                readySem.signal()
            case .failed(let err):
                startError = err
                readySem.signal()
            case .cancelled:
                readySem.signal()
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        newListener.start(queue: queue)
        self.listener = newListener

        _ = readySem.wait(timeout: .now() + timeoutSeconds)
        if let startError {
            newListener.cancel()
            self.listener = nil
            throw startError
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        stateLock.lock()
        let conns = Array(activeConnections.values)
        activeConnections.removeAll()
        stateLock.unlock()
        for c in conns {
            c.cancel()
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        stateLock.lock()
        activeConnections[key] = connection
        stateLock.unlock()

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.stateLock.lock()
                self?.activeConnections.removeValue(forKey: key)
                self?.stateLock.unlock()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
        if let parsed = tryExtractNextRequest(from: buffer) {
            dispatchRequest(
                headerString: parsed.header,
                body: parsed.body,
                trailingBuffer: parsed.remaining,
                connection: connection
            )
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }

            if let parsed = self.tryExtractNextRequest(from: accumulated) {
                self.dispatchRequest(
                    headerString: parsed.header,
                    body: parsed.body,
                    trailingBuffer: parsed.remaining,
                    connection: connection
                )
                return
            }

            if isComplete || accumulated.count > 262_144 {
                connection.cancel()
                return
            }
            self.receiveHTTPRequest(on: connection, buffer: accumulated)
        }
    }

    private func tryExtractNextRequest(from accumulated: Data) -> (header: String, body: Data, remaining: Data)? {
        guard let headerRange = accumulated.range(of: Data("\r\n\r\n".utf8)) else {
            return nil
        }
        let headerData = accumulated[..<headerRange.lowerBound]
        let bodyOffset = headerRange.upperBound
        let headerStr = String(data: headerData, encoding: .utf8) ?? ""
        let contentLength = parseContentLength(from: headerStr)

        guard accumulated.count - bodyOffset >= contentLength else {
            return nil
        }
        let bodyEnd = bodyOffset + contentLength
        let bodyData = accumulated.subdata(in: bodyOffset..<bodyEnd)
        let remaining = accumulated.count > bodyEnd ? accumulated.subdata(in: bodyEnd..<accumulated.count) : Data()
        return (headerStr, bodyData, remaining)
    }

    private func parseContentLength(from headerStr: String) -> Int {
        for line in headerStr.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let val = lower.replacingOccurrences(of: "content-length:", with: "").trimmingCharacters(in: .whitespaces)
                return max(0, Int(val) ?? 0)
            }
        }
        return 0
    }

    private func wantsClose(from lines: [String]) -> Bool {
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("connection:") {
                return lower.contains("close")
            }
        }
        return false
    }

    private func dispatchRequest(
        headerString: String,
        body: Data,
        trailingBuffer: Data,
        connection: NWConnection
    ) {
        let lines = headerString.components(separatedBy: "\r\n")
        let shouldClose = wantsClose(from: lines)

        guard let requestLine = lines.first else {
            sendResponse(status: "400 Bad Request", contentType: "text/plain", body: Data(), headOnly: false, keepAlive: false, trailingBuffer: Data(), connection: connection)
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendResponse(status: "400 Bad Request", contentType: "text/plain", body: Data(), headOnly: false, keepAlive: false, trailingBuffer: Data(), connection: connection)
            return
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let components: URLComponents?
        if rawTarget.hasPrefix("http://") || rawTarget.hasPrefix("https://") {
            components = URLComponents(string: rawTarget)
        } else {
            components = URLComponents(string: "http://localhost" + (rawTarget.hasPrefix("/") ? rawTarget : "/\(rawTarget)"))
        }
        let path = components?.path ?? (rawTarget.split(separator: "?").first.map(String.init) ?? "/")
        let queryItems = components?.queryItems ?? []
        let isHead = (method == "HEAD")
        requestLogger?("\(method) \(rawTarget)")

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                break
            }
        }

        let keepAlive = !shouldClose

        switch (method, path) {
        case ("GET", "/live.m3u8"), ("HEAD", "/live.m3u8"):
            if let msnStr = queryItems.first(where: { $0.name == "_HLS_msn" })?.value,
               let targetMsn = Int(msnStr) {
                let targetPart = queryItems.first(where: { $0.name == "_HLS_part" })?.value.flatMap(Int.init)
                store.waitForPlaylist(targetMsn: targetMsn, targetPart: targetPart, timeoutSeconds: 1.5) { [weak self] playlist in
                    self?.queue.async {
                        guard let self else { return }
                        if let playlist, let data = playlist.data(using: .utf8) {
                            self.sendResponse(status: "200 OK", contentType: "application/vnd.apple.mpegurl", body: data, headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
                        } else {
                            self.sendResponse(status: "503 Service Unavailable", contentType: "text/plain", body: Data("Buffering stream".utf8), extraHeaders: ["Retry-After": "1"], headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
                        }
                    }
                }
                return
            }

            if let playlist = store.buildPlaylist(), let data = playlist.data(using: .utf8) {
                sendResponse(status: "200 OK", contentType: "application/vnd.apple.mpegurl", body: data, headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
            } else {
                sendResponse(status: "503 Service Unavailable", contentType: "text/plain", body: Data("Buffering stream".utf8), extraHeaders: ["Retry-After": "1"], headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
            }

        case ("GET", "/init.mp4"), ("HEAD", "/init.mp4"):
            if let initData = store.getInitSegment() {
                sendDataWithOptionalRange(data: initData, contentType: "video/mp4", rangeHeader: rangeHeader, headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
            } else {
                sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data(), headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
            }

        case ("GET", let p) where p.hasPrefix("/part_") && p.hasSuffix(".m4s"),
             ("HEAD", let p) where p.hasPrefix("/part_") && p.hasSuffix(".m4s"):
            let numStr = p.replacingOccurrences(of: "/part_", with: "").replacingOccurrences(of: ".m4s", with: "")
            guard let globalIdx = Int(numStr) else {
                sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data(), headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
                return
            }
            if let partData = store.getPart(globalIndex: globalIdx) {
                sendDataWithOptionalRange(data: partData, contentType: "video/iso.segment", rangeHeader: rangeHeader, headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
            } else {
                store.waitForPart(globalIndex: globalIdx, timeoutSeconds: 1.5) { [weak self] partData in
                    self?.queue.async {
                        guard let self else { return }
                        if let partData {
                            self.sendDataWithOptionalRange(data: partData, contentType: "video/iso.segment", rangeHeader: rangeHeader, headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
                        } else {
                            self.sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data(), headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
                        }
                    }
                }
            }

        case ("GET", let p) where p.hasPrefix("/seg_") && p.hasSuffix(".m4s"),
             ("HEAD", let p) where p.hasPrefix("/seg_") && p.hasSuffix(".m4s"):
            let numStr = p.replacingOccurrences(of: "/seg_", with: "").replacingOccurrences(of: ".m4s", with: "")
            if let index = Int(numStr), let segData = store.getSegment(index: index) {
                sendDataWithOptionalRange(data: segData, contentType: "video/iso.segment", rangeHeader: rangeHeader, headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
            } else {
                sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data(), headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
            }

        case ("GET", "/status"), ("HEAD", "/status"):
            let snap = store.snapshot()
            let json = (try? JSONEncoder().encode(snap)) ?? Data("{}".utf8)
            sendResponse(status: "200 OK", contentType: "application/json", body: json, headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)

        case ("GET", "/config"):
            let cfg = store.currentConfig()
            let json = (try? JSONEncoder().encode(cfg)) ?? Data("{}".utf8)
            sendResponse(status: "200 OK", contentType: "application/json", body: json, headOnly: false, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)

        case ("POST", "/config"):
            if let decoded = try? JSONDecoder().decode(CropConfiguration.self, from: body) {
                store.updateConfig(decoded)
                sendResponse(status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8), headOnly: false, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
            } else {
                sendResponse(status: "400 Bad Request", contentType: "application/json", body: Data("{\"ok\":false}".utf8), headOnly: false, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
            }

        case ("POST", "/stop"):
            sendResponse(status: "200 OK", contentType: "application/json", body: Data("{\"stopping\":true}".utf8), headOnly: false, keepAlive: false, trailingBuffer: Data(), connection: connection)
            store.onStopRequested?()

        case ("GET", "/"):
            let info = "CollaCast 16:9 Local LL-HLS Server Active\nStream: /live.m3u8\nStatus: /status\nDirect TCP: \(CropConfiguration.directStreamPort)\n"
            sendResponse(status: "200 OK", contentType: "text/plain; charset=utf-8", body: Data(info.utf8), headOnly: false, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)

        default:
            sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8), headOnly: isHead, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
        }
    }

    private func sendDataWithOptionalRange(
        data: Data,
        contentType: String,
        rangeHeader: String?,
        headOnly: Bool,
        keepAlive: Bool,
        trailingBuffer: Data,
        connection: NWConnection
    ) {
        let total = data.count
        if let rangeHeader, let byteRange = parseByteRange(rangeHeader, totalSize: total) {
            let slice = data.subdata(in: byteRange.lowerBound..<(byteRange.upperBound + 1))
            let headers = [
                "Accept-Ranges": "bytes",
                "Content-Range": "bytes \(byteRange.lowerBound)-\(byteRange.upperBound)/\(total)"
            ]
            sendResponse(status: "206 Partial Content", contentType: contentType, body: slice, extraHeaders: headers, headOnly: headOnly, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
        } else {
            sendResponse(status: "200 OK", contentType: contentType, body: data, extraHeaders: ["Accept-Ranges": "bytes"], headOnly: headOnly, keepAlive: keepAlive, trailingBuffer: trailingBuffer, connection: connection)
        }
    }

    private func parseByteRange(_ header: String, totalSize: Int) -> ClosedRange<Int>? {
        guard totalSize > 0 else { return nil }
        let clean = header.lowercased().replacingOccurrences(of: "bytes=", with: "").trimmingCharacters(in: .whitespaces)
        guard !clean.contains(",") else { return nil }
        let bounds = clean.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard bounds.count == 2 else { return nil }

        if bounds[0].isEmpty, let suffixLen = Int(bounds[1]), suffixLen > 0 {
            let start = max(0, totalSize - suffixLen)
            return start...(totalSize - 1)
        }

        guard let start = Int(bounds[0]), start >= 0, start < totalSize else {
            return nil
        }
        if bounds[1].isEmpty {
            return start...(totalSize - 1)
        }
        guard let end = Int(bounds[1]), end >= start else {
            return nil
        }
        return start...min(end, totalSize - 1)
    }

    private func sendResponse(
        status: String,
        contentType: String,
        body: Data,
        extraHeaders: [String: String] = [:],
        headOnly: Bool,
        keepAlive: Bool,
        trailingBuffer: Data,
        connection: NWConnection
    ) {
        var headerLines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Cache-Control: no-cache, no-store, must-revalidate",
            "Connection: \(keepAlive ? "keep-alive" : "close")"
        ]
        if keepAlive {
            headerLines.append("Keep-Alive: timeout=15, max=200")
        }
        for (k, v) in extraHeaders {
            headerLines.append("\(k): \(v)")
        }
        let headerString = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
        var packet = Data(headerString.utf8)
        if !headOnly {
            packet.append(body)
        }

        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            if let self, keepAlive, error == nil {
                self.receiveHTTPRequest(on: connection, buffer: trailingBuffer)
            } else {
                connection.cancel()
            }
        })
    }
}
