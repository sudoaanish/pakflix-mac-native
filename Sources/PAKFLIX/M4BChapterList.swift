import Foundation

/// Reads the optional Nero chapter list used by some M4B encoders. All offsets
/// refer to the same session gateway resource, and reads are small and bounded.
enum M4BChapterList {
    private struct Atom {
        let content: Range<UInt64>
    }

    static func read(from url: URL) async throws -> [MediaChapter] {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let transport = URLSessionTransport(configuration: config)
        var fileLength: UInt64?

        func readBytes(_ offset: UInt64, count: Int) async throws -> [UInt8] {
            guard count > 0, count <= 65_536, offset <= UInt64(Int64.max) - UInt64(count) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try Task.checkCancellation()
            let end = offset + UInt64(count) - 1
            var request = URLRequest(url: url)
            request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            let (stream, response) = try await transport.bytes(for: request, active: { !Task.isCancelled })
            defer { stream.task.cancel() }
            guard let response = response as? HTTPURLResponse, response.statusCode == 206,
                  response.url == url, let range = response.value(forHTTPHeaderField: "Content-Range"),
                  range.hasPrefix("bytes \(offset)-\(end)/"),
                  let length = range.split(separator: "/").last.flatMap({ UInt64($0) }),
                  length > end, fileLength == nil || fileLength == length else {
                throw CocoaError(.fileReadCorruptFile)
            }
            fileLength = length
            var bytes = [UInt8]()
            for try await byte in stream {
                bytes.append(byte)
                if bytes.count == count { return bytes }
            }
            throw CocoaError(.fileReadCorruptFile)
        }

        func find(_ type: String, in bounds: Range<UInt64>?) async throws -> Atom? {
            var offset = bounds?.lowerBound ?? 0
            for _ in 0..<64 {
                if let limit = bounds?.upperBound ?? fileLength, limit - offset < 8 { return nil }
                let header = try await readBytes(offset, count: 8)
                let kind = String(decoding: header[4..<8], as: UTF8.self)
                guard let limit = bounds?.upperBound ?? fileLength else { return nil }
                let shortSize = number(header[0..<4])
                let headerSize: UInt64 = shortSize == 1 ? 16 : 8
                let size: UInt64
                if shortSize == 1 {
                    let extended = try await readBytes(offset + 8, count: 8)
                    size = number(extended[...])
                } else {
                    size = shortSize == 0 ? limit - offset : shortSize
                }
                guard size >= headerSize, size <= limit - offset else { return nil }
                let end = offset + size
                if kind == type { return Atom(content: (offset + headerSize)..<end) }
                offset = end
            }
            return nil
        }

        guard let movie = try await find("moov", in: nil),
              let userData = try await find("udta", in: movie.content),
              let list = try await find("chpl", in: userData.content),
              list.content.upperBound - list.content.lowerBound <= 65_536 else { return [] }
        let size = Int(list.content.upperBound - list.content.lowerBound)
        return chapters(try await readBytes(list.content.lowerBound, count: size))
    }

    static func chapters(_ data: [UInt8]) -> [MediaChapter] {
        guard data.count > 8, data[0] == 1 else { return [] }
        var cursor = 9
        var rows: [[String: Any]] = []
        for _ in 0..<Int(data[8]) {
            guard cursor + 9 <= data.count else { return [] }
            let ticks = number(data[cursor..<(cursor + 8)])
            let length = Int(data[cursor + 8])
            cursor += 9
            guard cursor + length <= data.count else { return [] }
            let title = String(decoding: data[cursor..<(cursor + length)], as: UTF8.self)
            rows.append(["time": Double(ticks) / 10_000_000, "title": title])
            cursor += length
        }
        return AudiobookChapters.embedded(rows)
    }

    private static func number(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        bytes.reduce(0) { ($0 << 8) | UInt64($1) }
    }
}
