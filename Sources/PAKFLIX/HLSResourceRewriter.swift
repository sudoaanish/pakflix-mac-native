import Foundation

// A strict subset of RFC 8216. Unknown tags fail closed, rather than assuming
// future URI-bearing tags are harmless. Attribute lists are parsed, not replaced.
enum HLSResourceRewriter {
    static func attributes(_ value: String) throws -> [(String, String, Bool)] {
        var result = [(String, String, Bool)](), rest = value[...], names = Set<String>()
        while !rest.isEmpty {
            guard let eq = rest.firstIndex(of: "=") else { throw GatewayError.unsupportedPlaylist }
            let key = String(rest[..<eq])
            guard !key.isEmpty, key.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || $0 == 45 }), names.insert(key).inserted else { throw GatewayError.unsupportedPlaylist }
            rest = rest[rest.index(after: eq)...]
            let quoted = rest.first == "\""
            let val: String
            if quoted {
                rest = rest.dropFirst()
                guard let end = rest.firstIndex(of: "\"") else { throw GatewayError.unsupportedPlaylist }
                val = String(rest[..<end]); rest = rest[rest.index(after: end)...]
            } else {
                let end = rest.firstIndex(of: ",") ?? rest.endIndex
                val = String(rest[..<end]); rest = rest[end...]
                guard !val.isEmpty, !val.contains("\"") else { throw GatewayError.unsupportedPlaylist }
            }
            result.append((key, val, quoted))
            guard result.count <= 64 else { throw GatewayError.unsupportedPlaylist }
            if !rest.isEmpty { guard rest.first == ",", rest.count > 1 else { throw GatewayError.unsupportedPlaylist }; rest = rest.dropFirst() }
        }
        return result
    }
    static func rewrite(_ data: Data, base: URL, parent: GatewayResourceDescriptor, authority: GatewaySessionAuthority, configuration: GatewayConfiguration,
                        register: (String, GatewayResourceKind, URL, [String]) throws -> String) throws -> Data {
        guard data.count <= configuration.maximumPlaylistBytes, let text = String(data: data, encoding: .utf8),
              !text.contains("\0"), !text.contains("\\"), !text.contains("{$") else { throw GatewayError.unsupportedPlaylist }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first == "#EXTM3U", lines.count <= configuration.maximumReferences * 4 + 100 else { throw GatewayError.unsupportedPlaylist }
        let simple: Set<String> = ["#EXTM3U", "#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE", "#EXT-X-DISCONTINUITY-SEQUENCE", "#EXTINF", "#EXT-X-ENDLIST", "#EXT-X-DISCONTINUITY", "#EXT-X-PLAYLIST-TYPE", "#EXT-X-BYTERANGE", "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-PROGRAM-DATE-TIME", "#EXT-X-GAP", "#EXT-X-IMAGES-ONLY"]
        let attr: Set<String> = ["#EXT-X-STREAM-INF", "#EXT-X-MEDIA", "#EXT-X-I-FRAME-STREAM-INF", "#EXT-X-IMAGE-STREAM-INF", "#EXT-X-TILES", "#EXT-X-MAP", "#EXT-X-KEY", "#EXT-X-SESSION-KEY", "#EXT-X-START"]
        var output = [String](), variant = false, pendingMedia = false
        var bytes = 0, references = 0
        func append(_ line: String) throws {
            bytes += line.utf8.count + 1
            guard bytes <= configuration.maximumRewrittenBytes else { throw GatewayError.capacity }
            output.append(line)
        }
        func reference(_ raw: String, _ kind: GatewayResourceKind, _ ancestors: [String]) throws -> String {
            references += 1
            guard references <= configuration.maximumReferences else { throw GatewayError.capacity }
            return try register(raw, kind, base, ancestors)
        }
        var ancestors = parent.ancestors
        let initial = GatewayResourceDescriptor.fingerprint(parent.url)
        let final = GatewayResourceDescriptor.fingerprint(try authority.policy.credentialFreeMediaURL(base))
        guard !ancestors.contains(initial), !ancestors.contains(final) else { throw GatewayError.cycle }
        ancestors.append(initial)
        if final != initial { ancestors.append(final) }
        guard ancestors.count < configuration.maximumDepth else { throw GatewayError.cycle }
        for line in lines {
            guard line.utf8.count <= 8192, !line.contains("\r"), !line.unicodeScalars.contains(where: { $0.value < 32 }) else { throw GatewayError.unsupportedPlaylist }
            if line.isEmpty { try append(line); continue }
            if !line.hasPrefix("#") {
                guard variant || pendingMedia else { throw GatewayError.unsupportedPlaylist }; try append(reference(line, variant ? .playlist : .media, ancestors)); variant = false; pendingMedia = false; continue
            }
            let tag = String(line.prefix { $0 != ":" })
            if simple.contains(tag) {
                if tag == "#EXTINF" {
                    guard !pendingMedia, !variant, let colon = line.firstIndex(of: ":"),
                          let duration = Double(line[line.index(after: colon)...].prefix { $0 != "," }), duration.isFinite, duration >= 0 else { throw GatewayError.unsupportedPlaylist }
                    pendingMedia = true
                }
                if ["#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE", "#EXT-X-DISCONTINUITY-SEQUENCE"].contains(tag) {
                    guard let value = line.split(separator: ":").last, value.utf8.allSatisfy({ (48...57).contains($0) }), UInt64(value) != nil else { throw GatewayError.unsupportedPlaylist }
                }
                if tag == "#EXT-X-BYTERANGE" {
                    guard let value = line.split(separator: ":").last, validByteRange(String(value)) else { throw GatewayError.unsupportedPlaylist }
                }
                if tag == "#EXT-X-PLAYLIST-TYPE" { guard line.hasSuffix(":VOD") || line.hasSuffix(":EVENT") else { throw GatewayError.unsupportedPlaylist } }
                // Plain metadata tags must never hide a network-opening URI.
                guard !line.contains("://"), !line.contains("URI="), try !authority.containsCredential(line) else { throw GatewayError.unsupportedPlaylist }
                try append(line); continue
            }
            guard attr.contains(tag), let colon = line.firstIndex(of: ":") else { throw GatewayError.unsupportedPlaylist }
            var attrs = try attributes(String(line[line.index(after: colon)...]))
            guard !variant || tag != "#EXT-X-STREAM-INF" else { throw GatewayError.unsupportedPlaylist }
            if tag == "#EXT-X-KEY" || tag == "#EXT-X-SESSION-KEY" {
                let dict = Dictionary(uniqueKeysWithValues: attrs.map { ($0.0, $0.1) })
                guard ["NONE", "AES-128"].contains(dict["METHOD"] ?? ""),
                      dict["KEYFORMAT"] == nil || dict["KEYFORMAT"] == "identity",
                      dict["METHOD"] == "NONE" || dict["URI"] != nil else { throw GatewayError.unsupportedPlaylist }
            }
            if ["#EXT-X-MAP", "#EXT-X-I-FRAME-STREAM-INF", "#EXT-X-IMAGE-STREAM-INF"].contains(tag) { guard attrs.contains(where: { $0.0 == "URI" }) else { throw GatewayError.unsupportedPlaylist } }
            for i in attrs.indices {
                let (key, value, quoted) = attrs[i]
                if key == "BYTERANGE" { guard validByteRange(value) else { throw GatewayError.unsupportedPlaylist } }
                if key == "URI" {
                    guard quoted, tag != "#EXT-X-START", tag != "#EXT-X-TILES", tag != "#EXT-X-STREAM-INF" else { throw GatewayError.unsupportedPlaylist }
                    let kind: GatewayResourceKind = ["#EXT-X-MEDIA", "#EXT-X-I-FRAME-STREAM-INF", "#EXT-X-IMAGE-STREAM-INF"].contains(tag) ? .playlist : .media
                    attrs[i] = (key, try reference(value, kind, ancestors), true)
                } else {
                    guard !key.contains("URI"), !value.contains("://"), try !authority.containsCredential(value) else { throw GatewayError.unsupportedPlaylist }
                }
            }
            variant = tag == "#EXT-X-STREAM-INF"
            try append(tag + ":" + attrs.map { $0.0 + "=" + ($0.2 ? "\"" + $0.1 + "\"" : $0.1) }.joined(separator: ","))
        }
        guard !variant && !pendingMedia else { throw GatewayError.unsupportedPlaylist }
        let result = output.joined(separator: "\n")
        guard try !authority.containsCredential(result) else { throw GatewayError.unsupportedPlaylist }
        return Data(result.utf8)
    }
    private static func validByteRange(_ value: String) -> Bool {
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy({ (48...57).contains($0) }) }),
              let count = Int64(parts[0]), count > 0 else { return false }
        if parts.count == 2 { guard let offset = Int64(parts[1]), offset >= 0, offset <= Int64.max - count else { return false } }
        return true
    }
}
