#if PAKFLIX_LOCAL_COVER_OVERRIDE
import AppKit
import CryptoKit
import ImageIO

@MainActor
extension AppModel {
    func audiobookLocalCoverURL(_ item: MediaItem) -> URL? {
        guard let file = audiobookCoverFile(item), FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }

    func importAudiobookCover(_ sourceURL: URL, item: MediaItem) throws {
        guard let file = audiobookCoverFile(item) else { throw CocoaError(.fileWriteNoPermission) }
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        let values = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= 20_000_000 else {
            throw CocoaError(.fileReadTooLarge)
        }
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1200
              ] as CFDictionary),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try jpeg.write(to: file, options: .atomic)
        audiobookRevision += 1
    }

    func resetAudiobookCover(_ item: MediaItem) throws {
        if let file = audiobookLocalCoverURL(item) { try FileManager.default.removeItem(at: file) }
        selectAudiobookCover(false, itemID: item.id)
    }

    private func audiobookCoverFile(_ item: MediaItem) -> URL? {
        guard item.isAudiobook, let owner = api.context, api.owns(owner) else { return nil }
        let identity = Data((owner.namespace + "|" + item.id).utf8)
        let filename = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        return AppEnvironment.current.applicationSupport
            .appendingPathComponent("AudiobookCovers", isDirectory: true)
            .appendingPathComponent(filename + ".jpg")
    }
}
#else
import Foundation

extension AppModel {
    func audiobookLocalCoverURL(_ item: MediaItem) -> URL? { nil }
}
#endif
