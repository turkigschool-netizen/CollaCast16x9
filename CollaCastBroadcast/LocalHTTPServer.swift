import Foundation
import Network

/// Lightweight Network.framework HTTP/1.1 server supporting Byte-Range requests (`206 Partial Content`)
/// required by `AVPlayer` and AirPlay receivers, plus live crop configuration endpoints.
final class LocalHTTPServer {
    private let port: UInt16
    private let store: HLSMemoryStore
    private let queue = DispatchQueue(label: "com.collacast.http", qos: .userInitiated)
    private var listener: NWListener?

    init(port: UInt16 = CropConfiguration.defaultPort, store: HLSMemoryStore) {
        self.port = port
        self.store = store
    }

    func start() throws {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "CollaCastHTTP", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid port"])
        }
        let listener = try NWListener(using: params, on: nwPort)
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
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

            if let headerRange = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = accumulated[..<headerRange.lowerBound]
                let bodyOffset = headerRange.upperBound
                let headerStr = String(data: headerData, encoding: .utf8) ?? ""
                let contentLength = self.parseContentLength(from: headerStr)

                if accumulated.count - bodyOffset >= contentLength {
                    let bodyData = accumulated.subdata(in: bodyOffset..<(bodyOffset + contentLength))
                    self.dispatchRequest(headerString: headerStr, body: bodyData, connection: connection)
                    return
                }
            }

            if isComplete || accumulated.count > 262_144 {
                connection.cancel()
                return
            }
            self.receiveHTTPRequest(on: connection, buffer: accumulated)
        }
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

    private func dispatchRequest(headerString: String, body: Data, connection: NWConnection) {
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendResponse(status: "400 Bad Request", contentType: "text/plain", body: Data(), headOnly: false, connection: connection)
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendResponse(status: "400 Bad Request", contentType: "text/plain", body: Data(), headOnly: false, connection: connection)
            return
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?").first.map(String.init) ?? "/"
        let isHead = (method == "HEAD")

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range:") {
                rangeHeader = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                break
            }
        }

        switch (method, path) {
        case ("GET", "/live.m3u8"), ("HEAD", "/live.m3u8"):
            if let playlist = store.buildPlaylist(), let data = playlist.data(using: .utf8) {
                sendResponse(status: "200 OK", contentType: "application/vnd.apple.mpegurl", body: data, headOnly: isHead, connection: connection)
            } else {
                sendResponse(
                    status: "503 Service Unavailable",
                    contentType: "text/plain",
                    body: Data("Buffering stream".utf8),
                    extraHeaders: ["Retry-After": "1"],
                    headOnly: isHead,
                    connection: connection
                )
            }

        case ("GET", "/init.mp4"), ("HEAD", "/init.mp4"):
            if let initData = store.getInitSegment() {
                sendDataWithOptionalRange(data: initData, contentType: "video/mp4", rangeHeader: rangeHeader, headOnly: isHead, connection: connection)
            } else {
                sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data(), headOnly: isHead, connection: connection)
            }

        case ("GET", let p) where p.hasPrefix("/seg_") && p.hasSuffix(".m4s"),
             ("HEAD", let p) where p.hasPrefix("/seg_") && p.hasSuffix(".m4s"):
            let numStr = p.replacingOccurrences(of: "/seg_", with: "").replacingOccurrences(of: ".m4s", with: "")
            if let index = Int(numStr), let segData = store.getSegment(index: index) {
                sendDataWithOptionalRange(data: segData, contentType: "video/iso.segment", rangeHeader: rangeHeader, headOnly: isHead, connection: connection)
            } else {
                sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data(), headOnly: isHead, connection: connection)
            }

        case ("GET", "/status"), ("HEAD", "/status"):
            let snap = store.snapshot()
            let json = (try? JSONEncoder().encode(snap)) ?? Data("{}".utf8)
            sendResponse(status: "200 OK", contentType: "application/json", body: json, headOnly: isHead, connection: connection)

        case ("GET", "/config"):
            let cfg = store.currentConfig()
            let json = (try? JSONEncoder().encode(cfg)) ?? Data("{}".utf8)
            sendResponse(status: "200 OK", contentType: "application/json", body: json, headOnly: false, connection: connection)

        case ("POST", "/config"):
            if let decoded = try? JSONDecoder().decode(CropConfiguration.self, from: body) {
                store.updateConfig(decoded)
                sendResponse(status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8), headOnly: false, connection: connection)
            } else {
                sendResponse(status: "400 Bad Request", contentType: "application/json", body: Data("{\"ok\":false}".utf8), headOnly: false, connection: connection)
            }

        case ("POST", "/stop"):
            sendResponse(status: "200 OK", contentType: "application/json", body: Data("{\"stopping\":true}".utf8), headOnly: false, connection: connection)
            store.onStopRequested?()

        case ("GET", "/"):
            let info = "CollaCast 16:9 Local HLS Server Active\nStream: /live.m3u8\nStatus: /status\n"
            sendResponse(status: "200 OK", contentType: "text/plain; charset=utf-8", body: Data(info.utf8), headOnly: false, connection: connection)

        default:
            sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8), headOnly: isHead, connection: connection)
        }
    }

    private func sendDataWithOptionalRange(
        data: Data,
        contentType: String,
        rangeHeader: String?,
        headOnly: Bool,
        connection: NWConnection
    ) {
        let total = data.count
        if let rangeHeader, let byteRange = parseByteRange(rangeHeader, totalSize: total) {
            let slice = data.subdata(in: byteRange.lowerBound..<(byteRange.upperBound + 1))
            let headers = [
                "Accept-Ranges": "bytes",
                "Content-Range": "bytes \(byteRange.lowerBound)-\(byteRange.upperBound)/\(total)"
            ]
            sendResponse(status: "206 Partial Content", contentType: contentType, body: slice, extraHeaders: headers, headOnly: headOnly, connection: connection)
        } else {
            sendResponse(status: "200 OK", contentType: contentType, body: data, extraHeaders: ["Accept-Ranges": "bytes"], headOnly: headOnly, connection: connection)
        }
    }

    private func parseByteRange(_ header: String, totalSize: Int) -> ClosedRange<Int>? {
        guard totalSize > 0 else { return nil }
        let clean = header.lowercased().replacingOccurrences(of: "bytes=", with: "").trimmingCharacters(in: .whitespaces)
        // Handle single byte range; multi-range requests fall back to 200 OK.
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
        connection: NWConnection
    ) {
        var headerLines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Cache-Control: no-cache, no-store, must-revalidate",
            "Connection: close"
        ]
        for (k, v) in extraHeaders {
            headerLines.append("\(k): \(v)")
        }
        let headerString = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
        var packet = Data(headerString.utf8)
        if !headOnly {
            packet.append(body)
        }

        connection.send(content: packet, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
