import Foundation
import ZIPFoundation

public enum EbookArchiveError: Error, LocalizedError, Sendable {
    case invalidArchive
    case noEbook
    case resourceTooLarge
    case unsafeEntry(String)
    case extractionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArchive: "电子书压缩包已损坏或不是有效的 ZIP 文件"
        case .noEbook: "压缩包中没有可导入的电子书（TXT / EPUB / PDF / MOBI / AZW / UMD）"
        case .resourceTooLarge: "电子书压缩包条目过多、单本过大或压缩比异常，无法安全读取"
        case .unsafeEntry(let path): "电子书压缩包包含不安全的条目路径：\(path)"
        case .extractionFailed(let detail): "解压电子书压缩包失败：\(detail)"
        }
    }
}

/// Detects `.zip` archives that actually contain books (TXT / EPUB / PDF /
/// MOBI / AZW / UMD) and unpacks those entries into a caller-provided staging
/// directory so each book can be imported as its own shelf entry.
///
/// Archives that hold comics go through `ComicArchiveBook` instead: `.cbz`
/// is always a comic, and `.zip` is checked for ebooks first, then comics.
public struct EbookArchiveBook {
    public static let ebookExtensions: Set<String> = ["txt", "epub", "pdf", "mobi", "azw", "umd"]
    private static let maximumEntryCount = 50_000
    private static let maximumEntryBytes: UInt64 = 64 * 1_024 * 1_024
    private static let maximumTotalBytes: UInt64 = 512 * 1_024 * 1_024
    private static let maximumCompressionRatio = 200.0
    private static let ratioGraceBytes: UInt64 = 1_024 * 1_024

    private struct Candidate {
        let path: String
        let entry: Entry
        let ext: String
    }

    private let url: URL
    private let candidates: [Candidate]

    public init(url: URL) throws {
        self.url = url
        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) }
        catch { throw EbookArchiveError.invalidArchive }

        var seen = Set<String>()
        var found: [Candidate] = []
        var count = 0
        for entry in archive {
            count += 1
            guard count <= Self.maximumEntryCount else { throw EbookArchiveError.resourceTooLarge }
            if entry.type == .symlink { throw EbookArchiveError.unsafeEntry(entry.path) }
            guard Self.safePath(entry.path) else { throw EbookArchiveError.unsafeEntry(entry.path) }
            if Self.isIgnoredSystemEntry(entry.path) { continue }
            if entry.type == .directory { continue }
            guard entry.type == .file else { throw EbookArchiveError.unsafeEntry(entry.path) }
            guard seen.insert(entry.path).inserted else { throw EbookArchiveError.unsafeEntry(entry.path) }
            let ext = (entry.path as NSString).pathExtension.lowercased()
            guard Self.ebookExtensions.contains(ext) else { continue }
            found.append(Candidate(path: entry.path, entry: entry, ext: ext))
        }
        guard !found.isEmpty else { throw EbookArchiveError.noEbook }
        self.candidates = found.sorted { Self.naturalLess($0.path, $1.path) }
    }

    /// Cheap probe used to tell ebook archives apart from comic ZIPs.
    /// Returns `false` for anything unsafe or unreadable instead of throwing.
    public static func containsEbook(at url: URL) -> Bool {
        guard url.isFileURL, url.pathExtension.lowercased() == "zip" else { return false }
        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) } catch { return false }
        var seen = Set<String>()
        var count = 0
        for entry in archive {
            count += 1
            if count > maximumEntryCount { return false }
            if entry.type == .symlink { return false }
            guard safePath(entry.path) else { return false }
            if isIgnoredSystemEntry(entry.path) { continue }
            if entry.type == .directory { continue }
            guard entry.type == .file, seen.insert(entry.path).inserted else { return false }
            let ext = (entry.path as NSString).pathExtension.lowercased()
            if ebookExtensions.contains(ext) { return true }
        }
        return false
    }

    /// Extracts every ebook entry into `staging` (opaque `UUID.ext` files) and
    /// returns the written URLs in natural order of their archive paths.
    /// Nested ZIPs are skipped: only the listed ebook extensions are unpacked.
    public func extractEbookFiles(to staging: URL) throws -> [URL] {
        let fm = FileManager.default
        do { try fm.createDirectory(at: staging, withIntermediateDirectories: true) }
        catch { throw EbookArchiveError.extractionFailed(error.localizedDescription) }
        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) }
        catch { throw EbookArchiveError.invalidArchive }

        var written: [URL] = []
        var total: UInt64 = 0
        do {
            for candidate in candidates {
                let entry = candidate.entry
                let declared = entry.uncompressedSize
                guard declared > 0, declared <= Self.maximumEntryBytes else {
                    throw EbookArchiveError.resourceTooLarge
                }
                if declared > Self.ratioGraceBytes {
                    let compressed = entry.compressedSize
                    guard compressed > 0 else { throw EbookArchiveError.resourceTooLarge }
                    guard Double(declared) / Double(compressed) <= Self.maximumCompressionRatio else {
                        throw EbookArchiveError.resourceTooLarge
                    }
                }
                guard total + declared <= Self.maximumTotalBytes else {
                    throw EbookArchiveError.resourceTooLarge
                }
                total += declared

                let limit = Int(Self.maximumEntryBytes)
                var data = Data()
                data.reserveCapacity(Int(declared))
                _ = try archive.extract(entry) { chunk in
                    guard data.count + chunk.count <= limit else {
                        throw EbookArchiveError.resourceTooLarge
                    }
                    data.append(chunk)
                }
                guard data.count == Int(declared) else {
                    throw EbookArchiveError.extractionFailed(candidate.path)
                }
                let destination = staging.appendingPathComponent(UUID().uuidString + "." + candidate.ext)
                try data.write(to: destination, options: .atomic)
                written.append(destination)
            }
        } catch {
            for file in written { try? fm.removeItem(at: file) }
            throw error
        }
        return written
    }

    // MARK: - Helpers

    private static func isIgnoredSystemEntry(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        if parts.contains("__MACOSX") { return true }
        if let last = parts.last,
           last.hasPrefix("._") || last == ".DS_Store" || last.caseInsensitiveCompare("Thumbs.db") == .orderedSame {
            return true
        }
        return false
    }

    static func safePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    private static func asciiDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 48 && scalar.value <= 57
    }

    static func naturalLess(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.unicodeScalars)
        let right = Array(rhs.unicodeScalars)
        var i = 0
        var j = 0
        while i < left.count && j < right.count {
            let l = left[i]
            let r = right[j]
            if asciiDigit(l) && asciiDigit(r) {
                var li = i
                while li < left.count && asciiDigit(left[li]) { li += 1 }
                var rj = j
                while rj < right.count && asciiDigit(right[rj]) { rj += 1 }
                var lz = i
                while lz + 1 < li && left[lz] == "0" { lz += 1 }
                var rz = j
                while rz + 1 < rj && right[rz] == "0" { rz += 1 }
                let lLength = li - lz
                let rLength = rj - rz
                if lLength != rLength { return lLength < rLength }
                for offset in 0..<lLength where left[lz + offset] != right[rz + offset] {
                    return left[lz + offset] < right[rz + offset]
                }
                i = li
                j = rj
                continue
            }
            if l != r { return l.value < r.value }
            i += 1
            j += 1
        }
        if i == left.count && j == right.count { return false }
        return i == left.count
    }
}
