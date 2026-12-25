import Foundation

enum GatewayByteRange: Equatable, Sendable {
    case offsets(Int64, Int64?), suffix(Int64)
    init(_ value: String) throws {
        guard value.hasPrefix("bytes=") else { throw GatewayError.invalidRequest }
        let parts = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.count <= 18 && $0.utf8.allSatisfy({ (48...57).contains($0) }) }) else { throw GatewayError.invalidRequest }
        if parts[0].isEmpty {
            guard let size = Int64(parts[1]), size > 0 else { throw GatewayError.invalidRequest }; self = .suffix(size)
        } else {
            guard let start = Int64(parts[0]), start >= 0 else { throw GatewayError.invalidRequest }
            let end = parts[1].isEmpty ? nil : Int64(parts[1])
            guard parts[1].isEmpty || end != nil, end == nil || end! >= start else { throw GatewayError.invalidRequest }
            self = .offsets(start, end)
        }
    }
    var header: String {
        switch self { case .offsets(let start, let end): return "bytes=\(start)-\(end.map(String.init) ?? "")"; case .suffix(let count): return "bytes=-\(count)" }
    }
}

struct GatewayHTTPRequest: Sendable {
    let method: String, target: String
    let range: GatewayByteRange?
    init(_ data: Data, host: String) throws {
        guard data.count <= 16_384, let raw = String(data: data, encoding: .utf8), raw.hasSuffix("\r\n\r\n"),
              raw.unicodeScalars.allSatisfy({ ($0.value >= 32 && $0.value < 127) || $0 == "\r" || $0 == "\n" }) else { throw GatewayError.invalidRequest }
        let lines = raw.components(separatedBy: "\r\n")
        let request = lines[0].components(separatedBy: " ")
        guard request.count == 3, ["GET", "HEAD"].contains(request[0]), request[2] == "HTTP/1.1",
              request[1].utf8.count <= 4096, request[1].hasPrefix("/"),
              !request[1].contains("%"), !request[1].contains("?"), !request[1].contains("#") else { throw GatewayError.invalidRequest }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t") else { throw GatewayError.invalidRequest }
            let key = String(line[..<colon]).lowercased()
            guard !key.isEmpty, key.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }), headers[key] == nil, headers.count < 64 else { throw GatewayError.invalidRequest }
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !value.contains("\r"), !value.contains("\n") else { throw GatewayError.invalidRequest }
            headers[key] = value
        }
        guard headers["host"] == host, headers["origin"] == nil, headers["transfer-encoding"] == nil, headers["expect"] == nil,
              headers["content-length"] == nil || headers["content-length"] == "0",
              headers["sec-fetch-site"] == nil || ["none", "same-origin"].contains(headers["sec-fetch-site"]!) else { throw GatewayError.invalidRequest }
        method = request[0]; target = request[1]; range = try headers["range"].map(GatewayByteRange.init)
    }
}

struct GatewayHTTPResponse: Sendable {
    let status: Int
    let fields: [(String, String)]
    let length: Int64?
    let mime: String
    init(_ response: HTTPURLResponse, requested: GatewayByteRange?) throws {
        status = response.statusCode
        if let framing = response.value(forHTTPHeaderField: "Transfer-Encoding") {
            guard framing.lowercased() == "chunked", response.value(forHTTPHeaderField: "Content-Length") == nil else { throw GatewayError.invalidResponse }
        }
        guard let encoding = response.value(forHTTPHeaderField: "Content-Encoding"), !encoding.isEmpty else {
            (fields, length, mime) = try Self.fields(response, requested: requested); return
        }
        guard encoding.lowercased() == "identity" else { throw GatewayError.invalidResponse }
        (fields, length, mime) = try Self.fields(response, requested: requested)
    }
    private static func number(_ text: String) throws -> Int64 {
        guard !text.isEmpty, text.count <= 19, text.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int64(text), n >= 0 else { throw GatewayError.invalidResponse }
        return n
    }
    private static func fields(_ response: HTTPURLResponse, requested: GatewayByteRange?) throws -> ([(String, String)], Int64?, String) {
        let status = response.statusCode
        guard [200, 206, 416].contains(status) || (400...599).contains(status) else { throw GatewayError.invalidResponse }
        if status >= 400 {
            var fields = [("Content-Length", "0")]
            if status == 416 {
                guard let value = response.value(forHTTPHeaderField: "Content-Range"), value.hasPrefix("bytes */") else { throw GatewayError.invalidResponse }
                let total = try number(String(value.dropFirst(8))); fields.append(("Content-Range", "bytes */\(total)"))
            }
            if let retry = response.value(forHTTPHeaderField: "Retry-After"), let seconds = Int(retry), (0...60).contains(seconds) { fields.append(("Retry-After", String(seconds))) }
            return (fields, 0, "application/octet-stream")
        }
        let mime = response.mimeType?.lowercased() ?? "application/octet-stream"
        let known: Set<String> = ["video/mp4", "video/x-matroska", "video/mp2t", "video/iso.segment", "video/webm", "audio/aac", "audio/mp4", "audio/mpeg", "audio/wav", "text/vtt", "image/jpeg", "application/octet-stream"]
        var fields = [("Content-Type", known.contains(mime) ? mime : "application/octet-stream")]
        let length = try response.value(forHTTPHeaderField: "Content-Length").map(number)
        if let length { fields.append(("Content-Length", String(length))) }
        if status == 206 {
            guard let requested, let range = response.value(forHTTPHeaderField: "Content-Range"), range.hasPrefix("bytes ") else { throw GatewayError.invalidResponse }
            let pieces = range.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
            guard pieces.count == 2 else { throw GatewayError.invalidResponse }
            let offsets = pieces[0].split(separator: "-", omittingEmptySubsequences: false)
            guard offsets.count == 2 else { throw GatewayError.invalidResponse }
            let start = try number(String(offsets[0])), end = try number(String(offsets[1]))
            let total = pieces[1] == "*" ? nil : try number(String(pieces[1]))
            guard end >= start, end < Int64.max, length == nil || length == end - start + 1, total == nil || end < total! else { throw GatewayError.invalidResponse }
            switch requested {
            case .offsets(let desiredStart, let desiredEnd):
                guard start == desiredStart, desiredEnd == nil || end <= desiredEnd! else { throw GatewayError.invalidResponse }
            case .suffix(let size):
                guard let total, start == max(0, total - size), end == total - 1 else { throw GatewayError.invalidResponse }
            }
            fields.append(("Content-Range", "bytes \(start)-\(end)/\(total.map(String.init) ?? "*")"))
        } else if response.value(forHTTPHeaderField: "Content-Range") != nil { throw GatewayError.invalidResponse }
        if response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes" { fields.append(("Accept-Ranges", "bytes")) }
        return (fields, length, mime)
    }
    static func header(_ status: Int, fields: [(String, String)]) -> Data {
        // Fields originate only from typed/allowlisted parsing, never reflection.
        Data(("HTTP/1.1 \(status) \(status == 200 ? "OK" : status == 206 ? "Partial Content" : "Request Failed")\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n" + fields.map { $0.0 + ": " + $0.1 + "\r\n" }.joined() + "\r\n").utf8)
    }
}
