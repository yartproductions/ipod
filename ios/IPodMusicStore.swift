import Foundation
import CryptoKit
import AVFoundation
import zlib

/// The app's own song library: every song file lives in Documents/IPodMusic/<id>.<ext>.
/// The page sends each song in chunks; the store checks size and SHA-256 before keeping it, so a song is
/// only ever reported as stored when its bytes are exactly the ones the page sent.
final class IPodMusicStore {
    static let shared = IPodMusicStore()

    let musicDir: URL
    let artDir: URL
    private let io = DispatchQueue(label: "ipod.musicstore")

    private final class Upload {
        let temp: URL
        let handle: FileHandle
        var hasher = SHA256()
        var written = 0
        let expectSize: Int
        let expectSha: String
        let ext: String
        init(temp: URL, handle: FileHandle, expectSize: Int, expectSha: String, ext: String) {
            self.temp = temp; self.handle = handle; self.expectSize = expectSize; self.expectSha = expectSha; self.ext = ext
        }
    }
    private var uploads: [String: Upload] = [:]

    private init() {
        // Library lives in Documents/ so File Sharing (UIFileSharingEnabled) exposes it in
        // Finder and the Files app, letting songs be copied out without deleting them.
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        musicDir = base.appendingPathComponent("IPodMusic", isDirectory: true)
        artDir = base.appendingPathComponent("IPodArt", isDirectory: true)
        for dir in [musicDir, artDir] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        Self.migrateFromApplicationSupport()
    }

    /// One-time move of an existing library from the old Application Support location (used
    /// before File Sharing was added) into Documents, so songs survive the switch and appear
    /// in Finder. Safe: moves each file, falls back to copy+remove, and never overwrites.
    private static func migrateFromApplicationSupport() {
        let fm = FileManager.default
        guard let appSup = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        for sub in ["IPodMusic", "IPodArt"] {
            let old = appSup.appendingPathComponent(sub, isDirectory: true)
            let new = docs.appendingPathComponent(sub, isDirectory: true)
            guard fm.fileExists(atPath: old.path),
                  let names = try? fm.contentsOfDirectory(atPath: old.path) else { continue }
            for name in names {
                let src = old.appendingPathComponent(name)
                let dst = new.appendingPathComponent(name)
                if fm.fileExists(atPath: dst.path) { continue }   // already migrated; leave both alone
                do { try fm.moveItem(at: src, to: dst) }
                catch {
                    if (try? fm.copyItem(at: src, to: dst)) != nil { try? fm.removeItem(at: src) }
                }
            }
            // Remove the old folder only once it is empty.
            if let left = try? fm.contentsOfDirectory(atPath: old.path), left.isEmpty {
                try? fm.removeItem(at: old)
            }
        }
    }

    /// Ids only ever use letters, digits, - and _ in file names.
    static func safe(_ id: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let cleaned = String(id.filter { allowed.contains($0) })
        return cleaned.isEmpty ? "song" : String(cleaned.prefix(80))
    }

    static func safeExt(_ ext: String) -> String {
        let e = ext.lowercased().filter { $0.isLetter || $0.isNumber }
        return e.isEmpty ? "mp3" : String(e.prefix(5))
    }

    /// The stored file for a song id, if there is one.
    func fileURL(for id: String) -> URL? {
        let stem = Self.safe(id) + "."
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: musicDir.path) else { return nil }
        guard let name = names.first(where: { $0.hasPrefix(stem) && !$0.hasSuffix(".part") }) else { return nil }
        return musicDir.appendingPathComponent(name)
    }

    func artURL(for id: String) -> URL? {
        let url = artDir.appendingPathComponent(Self.safe(id) + ".jpg")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// { id: { size, art } } for every stored song.
    func inventory() -> [String: Any] {
        var out: [String: Any] = [:]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: musicDir.path)) ?? []
        for name in names where !name.hasSuffix(".part") {
            let url = musicDir.appendingPathComponent(name)
            let id = (name as NSString).deletingPathExtension
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            out[id] = ["size": size, "art": artURL(for: id) != nil]
        }
        return out
    }

    // MARK: upload in chunks

    func begin(id: String, ext: String, size: Int, sha: String) throws {
        try io.sync {
            if let old = uploads.removeValue(forKey: id) { try? old.handle.close(); try? FileManager.default.removeItem(at: old.temp) }
            let temp = musicDir.appendingPathComponent(Self.safe(id) + ".part")
            FileManager.default.createFile(atPath: temp.path, contents: nil)
            let handle = try FileHandle(forWritingTo: temp)
            uploads[id] = Upload(temp: temp, handle: handle, expectSize: size, expectSha: sha.lowercased(), ext: Self.safeExt(ext))
        }
    }

    func chunk(id: String, base64: String) throws {
        guard let data = Data(base64Encoded: base64) else { throw StoreError.badChunk }
        try io.sync {
            guard let up = uploads[id] else { throw StoreError.noUpload }
            try up.handle.write(contentsOf: data)
            up.hasher.update(data: data)
            up.written += data.count
        }
    }

    /// Finishes an upload. Only moves the file into place when size and checksum match.
    func end(id: String) throws -> [String: Any] {
        try io.sync {
            guard let up = uploads.removeValue(forKey: id) else { throw StoreError.noUpload }
            try? up.handle.close()
            let sha = up.hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard up.written == up.expectSize, sha == up.expectSha else {
                try? FileManager.default.removeItem(at: up.temp)
                return ["ok": false, "reason": "checksum", "size": up.written, "sha": sha]
            }
            if let existing = fileURL(for: id) { try? FileManager.default.removeItem(at: existing) }
            let final = musicDir.appendingPathComponent(Self.safe(id) + "." + up.ext)
            try FileManager.default.moveItem(at: up.temp, to: final)
            return ["ok": true, "size": up.written, "sha": sha]
        }
    }

    /// Re-reads a stored file and checks it is a playable song of the expected size and checksum.
    func verify(id: String, size: Int, sha: String) async -> [String: Any] {
        guard let url = fileURL(for: id) else { return ["ok": false, "reason": "missing"] }
        guard let got = Self.sha256(of: url) else { return ["ok": false, "reason": "unreadable"] }
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
        guard fileSize == size, got == sha.lowercased() else { return ["ok": false, "reason": "checksum"] }
        let asset = AVURLAsset(url: url)
        do {
            let playable = try await asset.load(.isPlayable)
            let duration = try await asset.load(.duration)
            let seconds = CMTimeGetSeconds(duration)
            guard playable, seconds.isFinite, seconds > 0 else { return ["ok": false, "reason": "unplayable"] }
            return ["ok": true, "duration": seconds]
        } catch {
            return ["ok": false, "reason": "unplayable"]
        }
    }

    static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let data = try? handle.read(upToCount: 1 << 20) else { return nil }
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Part of a stored song, for page features that need the bytes (quiz, lyrics tags, export).
    func read(id: String, offset: Int, length: Int) -> String? {
        guard let url = fileURL(for: id), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(max(0, offset)))
            let data = try handle.read(upToCount: max(0, min(length, 4 << 20))) ?? Data()
            return data.base64EncodedString()
        } catch { return nil }
    }

    func saveArt(id: String, dataURL: String) -> Bool {
        guard let comma = dataURL.firstIndex(of: ","),
              let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])) else { return false }
        let url = artDir.appendingPathComponent(Self.safe(id) + ".jpg")
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    func delete(id: String) {
        if let url = fileURL(for: id) { try? FileManager.default.removeItem(at: url) }
        if let art = artURL(for: id) { try? FileManager.default.removeItem(at: art) }
    }

    enum StoreError: Error { case badChunk, noUpload }
}

// MARK: - Music export: one ZIP of the whole library

/// Song info written into each exported file, so iTunes/Music and old iPods show the right name, artist,
/// album, track number and cover art.
struct MusicTags {
    var title = "", artist = "", album = "", track = 0
    var art: Data?

    init?(_ d: [String: Any]?) {
        guard let d else { return nil }
        title = d["title"] as? String ?? ""; artist = d["artist"] as? String ?? ""; album = d["album"] as? String ?? ""
        track = (d["track"] as? NSNumber)?.intValue ?? 0
        if let a = d["art"] as? String { art = Data(base64Encoded: a) }
    }

    var artIsPNG: Bool { art?.starts(with: [0x89, 0x50, 0x4E, 0x47]) ?? false }

    /// An ID3v2.3 tag (what MP3 players and classic iPods read).
    func id3() -> Data {
        func frame(_ id: String, _ body: Data) -> Data {
            var f = Data(id.utf8)
            f.be32(UInt32(body.count)); f.append(contentsOf: [0, 0]); f.append(body); return f
        }
        func text(_ id: String, _ v: String) -> Data? {
            guard !v.isEmpty else { return nil }
            var b = Data([1, 0xFF, 0xFE])                          // UTF-16 with BOM
            b.append(v.data(using: .utf16LittleEndian) ?? Data()); return frame(id, b)
        }
        var frames = Data()
        for f in [text("TIT2", title), text("TPE1", artist), text("TPE2", artist), text("TALB", album),
                  track > 0 ? text("TRCK", String(track)) : nil].compactMap({ $0 }) { frames.append(f) }
        if let art {
            var b = Data([0]); b.append(Data((artIsPNG ? "image/png" : "image/jpeg").utf8)); b.append(contentsOf: [0, 3, 0]); b.append(art)
            frames.append(frame("APIC", b))
        }
        var h = Data("ID3".utf8); h.append(contentsOf: [3, 0, 0])
        let n = frames.count
        h.append(contentsOf: [UInt8((n >> 21) & 0x7F), UInt8((n >> 14) & 0x7F), UInt8((n >> 7) & 0x7F), UInt8(n & 0x7F)])
        h.append(frames); return h
    }

    /// Length of an ID3v2 tag already at the start of an MP3, so it's replaced rather than doubled.
    static func existingID3Length(_ file: URL) -> UInt64 {
        guard let h = try? FileHandle(forReadingFrom: file) else { return 0 }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 10), d.count == 10, d.starts(with: Data("ID3".utf8)) else { return 0 }
        let b = [UInt8](d), size = (UInt64(b[6]) << 21) | (UInt64(b[7]) << 14) | (UInt64(b[8]) << 7) | UInt64(b[9])
        return size + 10 + ((b[5] & 0x10) != 0 ? 10 : 0)
    }

    /// A copy of an .m4a with iTunes tags (©nam, ©ART, ©alb, trkn, covr), audio passed through untouched.
    func taggedM4A(_ file: URL) -> URL? {
        let asset = AVURLAsset(url: file)
        guard let s = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough),
              s.supportedFileTypes.contains(.m4a) else { return nil }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("tag-\(UUID().uuidString).m4a")
        func item(_ id: AVMetadataIdentifier, _ v: NSCopying & NSObjectProtocol, _ type: String? = nil) -> AVMetadataItem {
            let m = AVMutableMetadataItem(); m.identifier = id; m.value = v
            if let type { m.dataType = type }
            return m
        }
        var items: [AVMetadataItem] = []
        if !title.isEmpty { items.append(item(.iTunesMetadataSongName, title as NSString)) }
        if !artist.isEmpty { items += [item(.iTunesMetadataArtist, artist as NSString), item(.iTunesMetadataAlbumArtist, artist as NSString)] }
        if !album.isEmpty { items.append(item(.iTunesMetadataAlbum, album as NSString)) }
        if track > 0 {
            let t = UInt16(clamping: track)
            items.append(item(.iTunesMetadataTrackNumber, Data([0, 0, UInt8(t >> 8), UInt8(t & 0xFF), 0, 0, 0, 0]) as NSData))
        }
        if let art {
            items.append(item(.iTunesMetadataCoverArt, art as NSData,
                              (artIsPNG ? kCMMetadataBaseDataType_PNG : kCMMetadataBaseDataType_JPEG) as String))
        }
        s.outputURL = out; s.outputFileType = .m4a; s.metadata = items
        let done = DispatchSemaphore(value: 0)
        s.exportAsynchronously { done.signal() }
        done.wait()
        guard s.status == .completed else { try? FileManager.default.removeItem(at: out); return nil }
        return out
    }
}

/// Writes a "stored" (uncompressed) ZIP straight from the song files on disk, a chunk at a time, so the
/// whole library fits in one ZIP without loading it into memory. Uses ZIP64 only when the archive passes 4 GB.
enum MusicZip {
    struct Entry {
        let path: String
        let file: URL?
        let data: Data?
        var tags: MusicTags? = nil
    }

    /// What actually goes into the ZIP for one entry: optional new tag bytes, then the file from `skip` on.
    private struct Source {
        var prefix = Data(), file: URL?, skip: UInt64 = 0, data: Data?, temp: URL?
        var size: UInt64 {
            if let data { return UInt64(data.count) }
            guard let file, let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let n = attrs[.size] as? NSNumber else { return UInt64(prefix.count) }
            return UInt64(prefix.count) + n.uint64Value - min(skip, n.uint64Value)
        }
        func each(_ body: (Data) throws -> Void) throws {
            if let data { try body(data); return }
            if !prefix.isEmpty { try body(prefix) }
            guard let file else { return }
            let h = try FileHandle(forReadingFrom: file); defer { try? h.close() }
            try h.seek(toOffset: skip)
            while true {
                let more: Bool = try autoreleasepool {
                    guard let d = try h.read(upToCount: 1 << 20), !d.isEmpty else { return false }
                    try body(d); return true
                }
                if !more { break }
            }
        }
    }

    enum Failure: LocalizedError {
        case noSpace(Int64)
        var errorDescription: String? {
            switch self {
            case .noSpace(let n): return "Not enough free space on this iPhone. The ZIP needs about \(ByteCountFormatter.string(fromByteCount: n, countStyle: .file)) free."
            }
        }
    }

    private static func source(_ e: Entry) -> Source {
        if let d = e.data { return Source(data: d) }
        guard let file = e.file else { return Source() }
        guard let tags = e.tags else { return Source(file: file) }
        switch file.pathExtension.lowercased() {
        case "mp3": return Source(prefix: tags.id3(), file: file, skip: MusicTags.existingID3Length(file))
        case "m4a", "mp4", "m4b":
            if let t = tags.taggedM4A(file) { return Source(file: t, temp: t) }
            return Source(file: file)
        default: return Source(file: file)
        }
    }

    static func write(_ entries: [Entry], to url: URL, progress: (Int, Int) -> Void) throws {
        var rough: Int64 = 0
        for e in entries {
            if let d = e.data { rough += Int64(d.count); continue }
            guard let f = e.file, let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
                  let n = attrs[.size] as? NSNumber else { continue }
            rough += n.int64Value
        }
        let need = rough + 64 * 1024 * 1024
        if let free = (try? url.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage,
           free > 0, free < need { throw Failure.noSpace(need) }

        try? FileManager.default.removeItem(at: url)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }

        let max32: UInt64 = 0xFFFF_FFFF
        var central = Data(), offset: UInt64 = 0
        for (i, e) in entries.enumerated() {
            let src = source(e)
            defer { if let t = src.temp { try? FileManager.default.removeItem(at: t) } }
            let name = Data(e.path.utf8), n = src.size
            var c32: uLong = crc32(0, nil, 0)
            try src.each { d in c32 = d.withUnsafeBytes { crc32(c32, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) } }
            let sum = UInt32(truncatingIfNeeded: c32)
            let big = n >= max32 || offset >= max32
            var h = Data()
            h.le32(0x0403_4b50); h.le16(big ? 45 : 20); h.le16(0x0800); h.le16(0)
            h.le16(0); h.le16(0x21)                                   // 1980-01-01 00:00
            h.le32(sum)
            h.le32(big ? UInt32(max32) : UInt32(n)); h.le32(big ? UInt32(max32) : UInt32(n))
            h.le16(UInt16(name.count)); h.le16(big ? 20 : 0)
            h.append(name)
            if big { h.le16(1); h.le16(16); h.le64(n); h.le64(n) }
            try out.write(contentsOf: h)
            try src.each { try out.write(contentsOf: $0) }

            var c = Data()
            c.le32(0x0201_4b50); c.le16(big ? 45 : 20); c.le16(big ? 45 : 20); c.le16(0x0800); c.le16(0)
            c.le16(0); c.le16(0x21)
            c.le32(sum)
            c.le32(big ? UInt32(max32) : UInt32(n)); c.le32(big ? UInt32(max32) : UInt32(n))
            c.le16(UInt16(name.count)); c.le16(big ? 28 : 0); c.le16(0); c.le16(0); c.le16(0); c.le32(0)
            c.le32(big ? UInt32(max32) : UInt32(offset))
            c.append(name)
            if big { c.le16(1); c.le16(24); c.le64(n); c.le64(n); c.le64(offset) }
            central.append(c)
            offset += UInt64(h.count) + n
            progress(i + 1, entries.count)
        }

        let cdOffset = offset, cdSize = UInt64(central.count), count = entries.count
        try out.write(contentsOf: central)
        let zip64 = cdOffset >= max32 || count >= 0xFFFF
        if zip64 {
            var z = Data()
            z.le32(0x0606_4b50); z.le64(44); z.le16(45); z.le16(45); z.le32(0); z.le32(0)
            z.le64(UInt64(count)); z.le64(UInt64(count)); z.le64(cdSize); z.le64(cdOffset)
            z.le32(0x0706_4b50); z.le32(0); z.le64(cdOffset + cdSize); z.le32(1)
            try out.write(contentsOf: z)
        }
        var end = Data()
        end.le32(0x0605_4b50); end.le16(0); end.le16(0)
        end.le16(zip64 ? 0xFFFF : UInt16(count)); end.le16(zip64 ? 0xFFFF : UInt16(count))
        end.le32(zip64 ? UInt32(max32) : UInt32(cdSize)); end.le32(zip64 ? UInt32(max32) : UInt32(cdOffset)); end.le16(0)
        try out.write(contentsOf: end)
    }
}

private extension Data {
    mutating func le16(_ v: UInt16) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func le32(_ v: UInt32) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func le64(_ v: UInt64) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func be32(_ v: UInt32) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
}
