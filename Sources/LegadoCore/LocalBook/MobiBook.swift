import Foundation
import ImageIO
import SwiftSoup

public enum MobiBookError: Error, LocalizedError, Sendable {
    case invalidBook
    case unsupportedFormat(String)
    case encrypted
    case noText
    case corruptedText
    case unsupportedCompression
    case decodingFailed
    case chapterOutOfRange
    case missingImage(Int)
    case resourceTooLarge

    public var errorDescription: String? {
        switch self {
        case .invalidBook: "MOBI 文件已损坏或不是有效的 PalmDOC / MOBI 书籍"
        case .unsupportedFormat(let detail): "暂不支持此 MOBI 格式：\(detail)"
        case .encrypted: "暂不支持加密或受 DRM 保护的 MOBI / AZW 文件"
        case .noText: "MOBI 文件中没有可阅读的正文"
        case .corruptedText: "MOBI 正文记录已损坏"
        case .unsupportedCompression: "暂不支持此 MOBI 压缩格式（HUFF/CDIC 尚未迁移）"
        case .decodingFailed: "无法解码 MOBI 正文编码"
        case .chapterOutOfRange: "MOBI 章节超出范围"
        case .missingImage(let record): "MOBI 图片记录不存在：\(record)"
        case .resourceTooLarge: "MOBI 文件中的记录过大，无法安全读取"
        }
    }
}

private struct MobiMetadata: Sendable {
    var title: String?
    var creators: [String] = []
    var description: String?
    var coverOffset: UInt32?
    var thumbnailOffset: UInt32?

    var author: String { creators.joined(separator: "、") }
}

private enum MobiTextEncoding: Sendable {
    case utf8
    case windows1252

    var stringEncoding: String.Encoding {
        switch self {
        case .utf8: .utf8
        case .windows1252: .windowsCP1252
        }
    }
}

private struct MobiSection: Sendable {
    let title: String
    let html: String
    let wordCount: Int
}

/// Reads local PalmDOC / Mobipocket 6 books without importing the full book
/// into the shelf database.  Supports uncompressed and PalmDOC-compressed text,
/// EXTH metadata, pagebreak chapters and embedded images.  KF8/AZW3, HUFF/CDIC
/// and encrypted files are rejected explicitly instead of returning garbled text.
public struct MobiBook: Sendable {
    public static let imageScheme = "legado-mobi"
    public static let maximumImageBytes = 32 * 1_024 * 1_024
    private static let maximumRecordBytes = 64 * 1_024 * 1_024
    private static let maximumDecodedTextBytes = 256 * 1_024 * 1_024
    private static let maximumHeaderBytes = 16 * 1_024 * 1_024

    private static let pageBreakRegex = try? NSRegularExpression(
        pattern: #"<\s*/{0,1}\s*mbp:pagebreak((?:\s+[^/>]*){0,1})/{0,1}\s*>\s*(?:<\s*/{0,1}\s*mbp:pagebreak\s*/{0,1}\s*>*)"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let titleRegex = try? NSRegularExpression(
        pattern: #"<title(?:\s[^>]*)?>(.*?)</title>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let tagRegex = try? NSRegularExpression(pattern: #"<[^>]+>"#)
    private static let xmlDeclarationRegex = try? NSRegularExpression(
        pattern: #"(?is)<\?xml[^>]*\?>|<!DOCTYPE[^>]*>"#
    )

    public let url: URL
    public let recordCount: Int
    private let recordRanges: [Range<Int>]
    private let compression: Int
    private let textRecordCount: Int
    private let encoding: MobiTextEncoding
    private let resourceStart: Int?
    private let trailingFlags: UInt32
    private let metadata: MobiMetadata

    public init(url: URL) throws {
        self.url = url
        let fileSize = try Self.fileSize(of: url)
        guard fileSize >= 78 else { throw MobiBookError.invalidBook }
        guard let prefix = try Self.readPrefix(url: url, count: 78) else { throw MobiBookError.invalidBook }
        guard let ident = String(data: Data(prefix[60..<68]), encoding: .ascii)?.uppercased(),
              ident == "BOOKMOBI" || ident == "TEXTREAD" else {
            throw MobiBookError.invalidBook
        }
        guard let count = Self.uint16BE(prefix, at: 76), count > 0 else { throw MobiBookError.invalidBook }
        let tableEnd = 78 + Int(count) * 8
        guard tableEnd <= fileSize else { throw MobiBookError.invalidBook }
        guard let tableData = try Self.readPrefix(url: url, count: tableEnd), tableData.count == tableEnd else {
            throw MobiBookError.invalidBook
        }
        var offsets: [Int] = []
        offsets.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            guard let raw = Self.uint32BE(tableData, at: 78 + index * 8) else { throw MobiBookError.invalidBook }
            let offset = Int(raw)
            guard offset >= tableEnd, offset < fileSize else { throw MobiBookError.invalidBook }
            if let previous = offsets.last, offset <= previous { throw MobiBookError.invalidBook }
            offsets.append(offset)
        }
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(offsets.count)
        for index in offsets.indices {
            let end = index + 1 < offsets.count ? offsets[index + 1] : fileSize
            guard end > offsets[index] else { throw MobiBookError.invalidBook }
            ranges.append(offsets[index]..<end)
        }
        guard let header = try Self.readRecord(from: url, range: ranges[0], limit: Self.maximumHeaderBytes) else {
            throw MobiBookError.invalidBook
        }
        guard header.count >= 40, Self.ascii(header, at: 16, count: 4) == "MOBI" else {
            throw MobiBookError.invalidBook
        }
        guard let compression = Self.uint16BE(header, at: 0) else { throw MobiBookError.invalidBook }
        let compressionValue = Int(compression)
        if compressionValue == 0x4448 { throw MobiBookError.unsupportedCompression }
        guard compressionValue == 1 || compressionValue == 2 else { throw MobiBookError.unsupportedCompression }
        guard let textRecordCount = Self.uint16BE(header, at: 8), textRecordCount > 0 else {
            throw MobiBookError.noText
        }
        let textCount = Int(textRecordCount)
        guard textCount < Int(count) else { throw MobiBookError.invalidBook }
        let encryption = Self.uint16BE(header, at: 12) ?? 0
        guard encryption == 0 else { throw MobiBookError.encrypted }
        guard let version = Self.uint32BE(header, at: 36) else { throw MobiBookError.invalidBook }
        if version >= 8 { throw MobiBookError.unsupportedFormat("KF8 / AZW3 需要独立解析器") }
        guard let encodingValue = Self.uint32BE(header, at: 28) else { throw MobiBookError.invalidBook }
        let textEncoding: MobiTextEncoding
        switch encodingValue {
        case 65001: textEncoding = .utf8
        case 1252: textEncoding = .windows1252
        default: throw MobiBookError.unsupportedFormat("文本编码 \(encodingValue)")
        }
        if let huffOffset = Self.uint32BE(header, at: 112), huffOffset != 0 {
            throw MobiBookError.unsupportedCompression
        }
        let headerLength = Self.uint32BE(header, at: 20).map(Int.init) ?? 0
        let exthFlags = Self.uint32BE(header, at: 128) ?? 0
        let trailingFlags = Self.uint32BE(header, at: 240) ?? 0
        let cover = Self.parseEXTH(header: header, headerLength: headerLength, flags: exthFlags, encoding: textEncoding,
                                   titleOffset: Self.uint32BE(header, at: 84).map(Int.init),
                                   titleLength: Self.uint32BE(header, at: 88).map(Int.init))
        if let boundary = cover.boundary, boundary != UInt32.max {
            throw MobiBookError.unsupportedFormat("包含 KF8 边界记录")
        }
        let resourceStartValue = Self.uint32BE(header, at: 108).map(Int.init)
        let resourceStart = resourceStartValue.flatMap { value in
            value > 0 && value < Int(count) ? value : nil
        }
        self.recordCount = Int(count)
        self.recordRanges = ranges
        self.compression = compressionValue
        self.textRecordCount = textCount
        self.encoding = textEncoding
        self.resourceStart = resourceStart
        self.trailingFlags = trailingFlags
        self.metadata = cover.metadata
    }

    // MARK: - Report / Chapters / Content

    public func report(url: URL, originalName: String) throws -> LocalBookImportReport {
        let stem = (originalName as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let metadataTitle = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (metadataTitle?.isEmpty == false ? metadataTitle : nil) ?? (stem.isEmpty ? "未命名 MOBI" : stem)
        var book = Book(bookUrl: url.absoluteString, name: displayName, author: metadata.author, origin: "local")
        book.originName = originalName
        book.type = 0
        book.canUpdate = false
        book.intro = metadata.description?.trimmingCharacters(in: .whitespacesAndNewlines)
        var config = BookReadConfig()
        config.useReplaceRule = false
        book.readConfig = config
        if let thumbnail = coverThumbnail() {
            book.coverUrl = "data:image/png;base64,\(thumbnail.base64EncodedString())"
        }
        let sections = try sections()
        let chapters = makeChapters(book: book, sections: sections)
        book.totalChapterNum = chapters.count
        book.latestChapterTitle = chapters.last?.title
        book.wordCount = "\(sections.reduce(0) { $0 + $1.wordCount }) 字"
        return LocalBookImportReport(book: book, chapters: chapters)
    }

    public func chapters(book: Book) throws -> [BookChapter] {
        makeChapters(book: book, sections: try sections())
    }

    public func content(book: Book, chapter: BookChapter) throws -> ChapterContentReport {
        let all = try sections()
        guard all.indices.contains(chapter.index) else { throw MobiBookError.chapterOutOfRange }
        let html = try sanitize(all[chapter.index].html)
        return .init(title: chapter.title, content: html, pagesVisited: 1)
    }

    public func coverThumbnail() -> Data? {
        for offset in [metadata.coverOffset, metadata.thumbnailOffset].compactMap({ $0 }) {
            guard let start = resourceStart, offset != UInt32.max else { continue }
            let record = start + Int(offset)
            guard record >= start, record < recordCount,
                  let data = try? readImageData(record: record),
                  let thumbnail = Self.downsampleThumbnail(data) else { continue }
            return thumbnail
        }
        return nil
    }

    public func readImageData(record: Int) throws -> Data {
        guard let start = resourceStart, record >= start, record < recordCount else {
            throw MobiBookError.missingImage(record)
        }
        guard let data = try Self.readRecord(from: url, range: recordRanges[record], limit: Self.maximumImageBytes) else {
            throw MobiBookError.missingImage(record)
        }
        return data
    }

    // MARK: - Image Address

    public static func imageAddress(forRecord record: Int) -> String {
        var components = URLComponents()
        components.scheme = imageScheme
        components.host = "image"
        components.queryItems = [URLQueryItem(name: "record", value: String(record))]
        return components.string ?? "\(imageScheme)://image?record=\(record)"
    }

    public static func recordIndex(fromImageAddress address: String) -> Int? {
        guard let components = URLComponents(string: address),
              components.scheme?.lowercased() == imageScheme,
              components.host == "image",
              let raw = components.queryItems?.first(where: { $0.name == "record" })?.value,
              let record = Int(raw), record >= 0 else { return nil }
        return record
    }

    public static func chapterURL(index: Int) -> String { "\(imageScheme)://chapter/\(index)" }

    // MARK: - Text Extraction

    private func makeChapters(book: Book, sections: [MobiSection]) -> [BookChapter] {
        sections.enumerated().map { index, section in
            var chapter = BookChapter(url: Self.chapterURL(index: index), title: section.title,
                                      bookUrl: book.bookUrl, index: index)
            chapter.wordCount = "\(section.wordCount) 字"
            return chapter
        }
    }

    private func sections() throws -> [MobiSection] {
        let html = try decodedText()
        let ns = html as NSString
        let ranges: [(location: Int, length: Int)]
        if let regex = Self.pageBreakRegex, ns.length > 0 {
            let matches = regex.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length))
            if matches.isEmpty {
                ranges = [(0, ns.length)]
            } else {
                var result: [(Int, Int)] = []
                var cursor = 0
                for match in matches {
                    if match.range.location > cursor {
                        result.append((cursor, match.range.location - cursor))
                    }
                    cursor = max(cursor, NSMaxRange(match.range))
                }
                if cursor < ns.length { result.append((cursor, ns.length - cursor)) }
                ranges = result
            }
        } else {
            ranges = [(0, ns.length)]
        }
        let rawSections = ranges
            .map { ns.substring(with: NSRange(location: $0.location, length: $0.length)) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !rawSections.isEmpty else { throw MobiBookError.noText }
        return rawSections.enumerated().map { index, value in
            let title = Self.fallbackTitle(for: value, index: index)
            let plain = Self.plainText(value)
            return MobiSection(title: title, html: value, wordCount: plain.count)
        }
    }

    private func decodedText() throws -> String {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw MobiBookError.invalidBook }
        defer { try? handle.close() }
        var result = Data()
        result.reserveCapacity(1_048_576)
        for textIndex in 0..<textRecordCount {
            let recordIndex = textIndex + 1
            guard recordIndex < recordRanges.count else { throw MobiBookError.invalidBook }
            let range = recordRanges[recordIndex]
            guard range.count <= Self.maximumRecordBytes else { throw MobiBookError.resourceTooLarge }
            do {
                try handle.seek(toOffset: UInt64(range.lowerBound))
                guard let raw = try handle.read(upToCount: range.count), raw.count == range.count else {
                    throw MobiBookError.corruptedText
                }
                let stripped = try Self.stripTrailingData(raw, flags: trailingFlags)
                let decoded = compression == 1 ? stripped : try Self.decompressPalmDoc(stripped)
                guard result.count + decoded.count <= Self.maximumDecodedTextBytes else {
                    throw MobiBookError.resourceTooLarge
                }
                result.append(decoded)
            } catch let error as MobiBookError {
                throw error
            } catch {
                throw MobiBookError.corruptedText
            }
        }
        var bytes = [UInt8](result)
        if bytes.last == 0x23 { bytes.removeLast() }
        let filtered = bytes.filter { byte in
            if byte == 0 { return false }
            if encoding == .windows1252 && (byte == 0x1E || byte == 0x02) { return false }
            return true
        }
        guard let text = String(data: Data(filtered), encoding: encoding.stringEncoding) else {
            throw MobiBookError.decodingFailed
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MobiBookError.noText }
        return text
    }

    private static func stripTrailingData(_ data: Data, flags rawFlags: UInt32) throws -> Data {
        let bytes = [UInt8](data)
        let size = bytes.count
        var flags = rawFlags >> 1
        var number = 0
        while flags != 0 {
            if flags & 1 != 0 {
                var bitPosition = 0
                var entrySize = 0
                var finished = false
                while !finished {
                    let index = size - number - 1
                    guard index >= 0, index < size else { throw MobiBookError.corruptedText }
                    let value = Int(bytes[index])
                    entrySize |= (value & 0x7F) << bitPosition
                    bitPosition += 7
                    number += 1
                    if value & 0x80 != 0 || bitPosition >= 28 || number >= size { finished = true }
                }
                number += entrySize
                guard number <= size else { throw MobiBookError.corruptedText }
            }
            flags >>= 1
        }
        if rawFlags & 1 != 0 {
            let offset = size - number - 1
            guard offset >= 0, offset < size else { throw MobiBookError.corruptedText }
            number += Int(bytes[offset] & 0x03) + 1
        }
        guard number <= size else { throw MobiBookError.corruptedText }
        return Data(bytes.prefix(size - number))
    }

    private static func decompressPalmDoc(_ data: Data) throws -> Data {
        let input = [UInt8](data)
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        var index = 0
        while index < input.count {
            let value = Int(input[index])
            index += 1
            switch value {
            case 0x00:
                output.append(0)
            case 0x01...0x08:
                guard index + value <= input.count else { throw MobiBookError.corruptedText }
                output.append(contentsOf: input[index..<(index + value)])
                index += value
            case 0x09...0x7F:
                output.append(UInt8(value))
            case 0xC0...0xFF:
                output.append(0x20)
                output.append(UInt8(value ^ 0x80))
            default:
                guard index < input.count else { throw MobiBookError.corruptedText }
                let next = Int(input[index])
                index += 1
                let distance = (((value << 8) | next) >> 3) & 0x7FF
                let length = (value & 0x07) + 3
                guard distance > 0, distance <= output.count else { throw MobiBookError.corruptedText }
                for _ in 0..<length {
                    output.append(output[output.count - distance])
                }
            }
            guard output.count <= maximumRecordBytes else { throw MobiBookError.resourceTooLarge }
        }
        return Data(output)
    }

    // MARK: - HTML Sanitizing

    private func sanitize(_ html: String) throws -> String {
        let document: Document
        do { document = try SwiftSoup.parseBodyFragment(html) }
        catch { return Self.stripDeclarations(html) }
        try document.select("title,script,style").remove()
        for element in try document.select("[style]").array() {
            let style = try element.attr("style")
            if style.range(of: #"(?i)display\s*:\s*none"#, options: .regularExpression) != nil {
                try element.remove()
            }
        }
        for image in try document.select("img").array() {
            var recindex = 0
            for name in ["lowrecindex", "recindex", "hirecindex"] {
                let value = try image.attr(name).trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = Int(value), parsed != 0 {
                    recindex = parsed
                    break
                }
            }
            if recindex > 0, let start = resourceStart {
                let record = start + recindex - 1
                if record >= start, record < recordCount {
                    _ = try image.attr("src", Self.imageAddress(forRecord: record))
                    continue
                }
            }
            try image.remove()
        }
        let result = try document.body()?.html() ?? document.html()
        return Self.stripDeclarations(result)
    }

    private static func stripDeclarations(_ value: String) -> String {
        guard let regex = xmlDeclarationRegex, !value.isEmpty else { return value }
        let ns = value as NSString
        return regex.stringByReplacingMatches(in: value, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: "")
    }

    private static func fallbackTitle(for html: String, index: Int) -> String {
        let ns = html as NSString
        if let regex = titleRegex,
           let match = regex.firstMatch(in: html, options: [], range: NSRange(location: 0, length: ns.length)),
           match.numberOfRanges > 1, match.range(at: 1).location != NSNotFound {
            let raw = ns.substring(with: match.range(at: 1))
            let plain = plainText(raw)
            let unescaped = (try? Parser.unescapeEntities(plain, true)) ?? plain
            let cleaned = unescaped.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return String(cleaned.prefix(120)) }
        }
        return index == 0 ? "卷首" : "第 \(index + 1) 节"
    }

    private static func plainText(_ html: String) -> String {
        var value = html.replacingOccurrences(of: #"(?is)<(script|style)[^>]*>.*?</\1>"#, with: " ", options: .regularExpression)
        if let regex = tagRegex, !value.isEmpty {
            let ns = value as NSString
            value = regex.stringByReplacingMatches(in: value, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: " ")
        }
        return ((try? Parser.unescapeEntities(value, true)) ?? value)
            .split(whereSeparator: { $0.isWhitespace })
            .joined()
    }

    // MARK: - Cover / Header Helpers

    private static func downsampleThumbnail(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 480,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private static func parseEXTH(
        header: Data, headerLength: Int, flags: UInt32, encoding: MobiTextEncoding,
        titleOffset: Int?, titleLength: Int?
    ) -> (metadata: MobiMetadata, boundary: UInt32?) {
        var metadata = MobiMetadata()
        var boundary: UInt32?
        let start = 16 + headerLength
        if flags & 0x40 != 0, start >= 0, start + 12 <= header.count,
           ascii(header, at: start, count: 4) == "EXTH",
           let declaredLength = uint32BE(header, at: start + 4).map(Int.init),
           let entryCount = uint32BE(header, at: start + 8) {
            let end = min(header.count, start + max(declaredLength, 12))
            var cursor = start + 12
            var parsed = 0
            while parsed < Int(entryCount), cursor + 8 <= end {
                guard let type = uint32BE(header, at: cursor),
                      let length = uint32BE(header, at: cursor + 4).map(Int.init),
                      length >= 8, cursor + length <= end else { break }
                let valueStart = cursor + 8
                let valueLength = length - 8
                let valueData = Data(header[valueStart..<(valueStart + valueLength)])
                cursor += length
                parsed += 1
                switch type {
                case 100:
                    if let value = decodeMetadata(valueData, encoding: encoding), !value.isEmpty {
                        metadata.creators.append(value)
                    }
                case 103:
                    if let value = decodeMetadata(valueData, encoding: encoding), !value.isEmpty {
                        metadata.description = value
                    }
                case 121:
                    if valueLength >= 4, let raw = uint32BE(header, at: valueStart) { boundary = raw }
                case 201:
                    if valueLength >= 4, let raw = uint32BE(header, at: valueStart), raw != UInt32.max {
                        metadata.coverOffset = raw
                    }
                case 202:
                    if valueLength >= 4, let raw = uint32BE(header, at: valueStart), raw != UInt32.max {
                        metadata.thumbnailOffset = raw
                    }
                case 503:
                    if let value = decodeMetadata(valueData, encoding: encoding), !value.isEmpty {
                        metadata.title = value
                    }
                default:
                    break
                }
            }
            if metadata.creators.isEmpty && metadata.title == nil && metadata.coverOffset == nil {
                // Keep the parsed structure even if only unrelated EXTH records were present.
            }
        }
        if metadata.title == nil, let offset = titleOffset, let length = titleLength,
           offset >= 0, length > 0, offset + length <= header.count {
            let data = Data(header[offset..<(offset + length)])
            metadata.title = decodeMetadata(data, encoding: encoding)
        }
        return (metadata, boundary)
    }

    private static func decodeMetadata(_ data: Data, encoding: MobiTextEncoding) -> String? {
        var bytes = [UInt8](data)
        while bytes.last == 0 { bytes.removeLast() }
        while bytes.first == 0 { bytes.removeFirst() }
        guard let value = String(data: Data(bytes), encoding: encoding.stringEncoding) else { return nil }
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func fileSize(of url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize, size > 0 else { throw MobiBookError.invalidBook }
        return size
    }

    private static func readPrefix(url: URL, count: Int) throws -> Data? {
        guard count >= 0 else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: count)
    }

    private static func readRecord(from url: URL, range: Range<Int>, limit: Int) throws -> Data? {
        guard range.count > 0, range.count <= limit else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        guard let data = try handle.read(upToCount: range.count), data.count == range.count else { return nil }
        return data
    }

    private static func uint16BE(_ data: Data, at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let base = data.startIndex + offset
        return (UInt16(data[base]) << 8) | UInt16(data[base + 1])
    }

    private static func uint32BE(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24) | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8) | UInt32(data[base + 3])
    }

    private static func ascii(_ data: Data, at offset: Int, count: Int) -> String? {
        guard offset >= 0, count >= 0, offset + count <= data.count else { return nil }
        let base = data.startIndex + offset
        return String(data: Data(data[base..<(base + count)]), encoding: .ascii)
    }
}

/// Caches parsed MOBI headers and record maps while reading embedded images.
public actor MobiBookImageStore {
    public static let shared = MobiBookImageStore()

    private struct CachedBook {
        let book: MobiBook
        let fileSize: Int64
        let modifiedAt: Date?
        var lastUsed: UInt64
    }

    private var cache: [URL: CachedBook] = [:]
    private var clock: UInt64 = 0
    private let capacity = 4

    public func imageData(forRecord record: Int, in bookURL: URL) throws -> Data {
        let values = try bookURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(values.fileSize ?? 0)
        let modified = values.contentModificationDate
        clock &+= 1
        if var existing = cache[bookURL], existing.fileSize == size, existing.modifiedAt == modified {
            existing.lastUsed = clock
            cache[bookURL] = existing
            return try existing.book.readImageData(record: record)
        }
        let book = try MobiBook(url: bookURL)
        if cache.count >= capacity, let oldest = cache.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            cache.removeValue(forKey: oldest)
        }
        cache[bookURL] = CachedBook(book: book, fileSize: size, modifiedAt: modified, lastUsed: clock)
        return try book.readImageData(record: record)
    }

    public func invalidate(url: URL) { cache.removeValue(forKey: url) }
}
