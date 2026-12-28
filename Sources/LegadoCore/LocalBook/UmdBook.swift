import Compression
import Foundation
import ImageIO

public enum UmdBookError: Error, LocalizedError, Sendable {
    case invalidBook
    case truncated
    case noText
    case corruptedText
    case unsupportedCompression
    case chapterOutOfRange
    case invalidOffset
    case resourceTooLarge

    public var errorDescription: String? {
        switch self {
        case .invalidBook: "UMD 文件已损坏或不是有效的 UMD 书籍"
        case .truncated: "UMD 文件内容被截断"
        case .noText: "UMD 文件中没有可阅读的正文"
        case .corruptedText: "UMD 正文已损坏，无法解码"
        case .unsupportedCompression: "暂不支持此 UMD 压缩格式"
        case .chapterOutOfRange: "UMD 章节超出范围"
        case .invalidOffset: "UMD 章节偏移无效"
        case .resourceTooLarge: "UMD 文件中的内容过大，无法安全读取"
        }
    }
}

/// Reads local `.umd` books (the Youdao / Chinese mobile e-book format) on demand.
///
/// A UMD file is a chain of `#` main segments (metadata + content tables) and
/// `$` additional segments (chapter offsets, chapter titles, zlib-compressed
/// text chunks and the cover image).  The book text is stored as UTF-16LE
/// with `U+2029` used as the line separator, which is normalised to `\n`.
/// Compressed chunks are zlib streams (2-byte header + raw DEFLATE + Adler-32).
public struct UmdBook: Sendable {
    public static let maximumFileBytes = 256 * 1_024 * 1_024
    public static let maximumContentBytes = 256 * 1_024 * 1_024
    public static let maximumChunkBytes = 64 * 1_024 * 1_024
    private static let maximumCoverBytes = 32 * 1_024 * 1_024
    private static let maximumChapterCount = 200_000

    public let url: URL
    public let umdType: Int
    private let metadata: Metadata
    private let offsets: [Int]
    private let titles: [String]
    private let content: Data
    private let coverData: Data?

    public init(url: URL) throws {
        self.url = url
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values?.isRegularFile == true, let size = values?.fileSize, size >= 8 else {
            throw UmdBookError.invalidBook
        }
        guard size <= Self.maximumFileBytes else { throw UmdBookError.resourceTooLarge }
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw UmdBookError.invalidBook
        }
        guard data.count >= 8 else { throw UmdBookError.invalidBook }
        let base = data.startIndex
        let magic = UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
        guard magic == 0xDE9A_9B89 else { throw UmdBookError.invalidBook }
        guard data[base + 4] == 0x23 else { throw UmdBookError.invalidBook }

        let parsed = try Self.parse(data)
        let contentCount = parsed.content.count
        var offsets = parsed.offsets
        while let last = offsets.last, last >= contentCount {
            offsets.removeLast()
        }
        var previous = -1
        for offset in offsets {
            guard offset % 2 == 0, offset > previous else { throw UmdBookError.invalidOffset }
            previous = offset
        }
        self.umdType = parsed.metadata.umdType
        self.metadata = parsed.metadata
        self.offsets = offsets
        self.titles = parsed.titles
        self.content = parsed.content
        self.coverData = parsed.cover
    }

    // MARK: - Report / Chapters / Content

    public func report(url: URL, originalName: String) throws -> LocalBookImportReport {
        guard !content.isEmpty else { throw UmdBookError.noText }
        let stem = (originalName as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let metadataTitle = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (metadataTitle?.isEmpty == false ? metadataTitle : nil)
            ?? (stem.isEmpty ? "未命名 UMD" : stem)
        var book = Book(bookUrl: url.absoluteString, name: displayName,
                        author: metadata.author ?? "", origin: "local")
        book.originName = originalName
        book.type = 0
        book.canUpdate = false
        book.kind = metadata.kind
        book.intro = makeIntro()
        var config = BookReadConfig()
        config.useReplaceRule = false
        book.readConfig = config
        if let thumbnail = coverThumbnail() {
            book.coverUrl = "data:image/png;base64,\(thumbnail.base64EncodedString())"
        }
        let built = try makeChapters(book: book)
        book.totalChapterNum = built.chapters.count
        book.latestChapterTitle = built.chapters.last?.title
        book.wordCount = "\(built.characters) 字"
        return LocalBookImportReport(book: book, chapters: built.chapters)
    }

    public func chapters(book: Book) throws -> [BookChapter] {
        try makeChapters(book: book).chapters
    }

    public func content(book: Book, chapter: BookChapter) throws -> ChapterContentReport {
        let slices = chapterSlices(bookName: book.name)
        guard slices.indices.contains(chapter.index) else { throw UmdBookError.chapterOutOfRange }
        let text = try Self.decodeText(contentSlice(of: slices[chapter.index].range))
        return .init(title: chapter.title, content: text, pagesVisited: 1)
    }

    public func coverThumbnail() -> Data? {
        guard let coverData, !coverData.isEmpty else { return nil }
        return Self.downsampleThumbnail(coverData)
    }

    public static func chapterURL(index: Int) -> String { "legado-umd://chapter/\(index)" }

    // MARK: - Chapters

    private struct ChapterSlice: Sendable {
        let title: String
        let range: Range<Int>
    }

    private func makeChapters(book: Book) throws -> (chapters: [BookChapter], characters: Int) {
        let slices = chapterSlices(bookName: book.name)
        guard !slices.isEmpty else { throw UmdBookError.noText }
        var chapters: [BookChapter] = []
        chapters.reserveCapacity(slices.count)
        var characters = 0
        for (index, slice) in slices.enumerated() {
            let text = try Self.decodeText(contentSlice(of: slice.range))
            characters += text.count
            var chapter = BookChapter(url: Self.chapterURL(index: index), title: slice.title,
                                      bookUrl: book.bookUrl, index: index)
            chapter.wordCount = "\(text.count) 字"
            chapters.append(chapter)
        }
        return (chapters, characters)
    }

    private func chapterSlices(bookName: String) -> [ChapterSlice] {
        guard !content.isEmpty else { return [] }
        if offsets.isEmpty {
            let title = bookName.trimmingCharacters(in: .whitespacesAndNewlines)
            return [ChapterSlice(title: title.isEmpty ? "正文" : title, range: 0..<content.count)]
        }
        var result: [ChapterSlice] = []
        result.reserveCapacity(offsets.count)
        for index in offsets.indices {
            let start = offsets[index]
            let end = index + 1 < offsets.count ? offsets[index + 1] : content.count
            let title: String
            if index < titles.count, !titles[index].isEmpty {
                title = titles[index]
            } else {
                title = "第 \(index + 1) 章"
            }
            result.append(ChapterSlice(title: title, range: start..<end))
        }
        return result
    }

    private func contentSlice(of range: Range<Int>) -> Data {
        let start = content.startIndex + range.lowerBound
        return content.subdata(in: start..<(start + range.count))
    }

    private func makeIntro() -> String? {
        var parts: [String] = []
        if let kind = metadata.kind, !kind.isEmpty { parts.append("类型：\(kind)") }
        let date = [metadata.year, metadata.month, metadata.day]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "-")
        if !date.isEmpty { parts.append("出版日期：\(date)") }
        if let publisher = metadata.publisher, !publisher.isEmpty { parts.append("出版商：\(publisher)") }
        if let retailer = metadata.retailer, !retailer.isEmpty { parts.append("零售商：\(retailer)") }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    // MARK: - Parsing

    private struct Metadata: Sendable {
        var umdType = 0
        var title: String?
        var author: String?
        var kind: String?
        var year: String?
        var month: String?
        var day: String?
        var publisher: String?
        var retailer: String?
        var declaredContentLength: Int?
        var declaredFileLength: Int?
    }

    private struct ParseResult: Sendable {
        var metadata = Metadata()
        var offsets: [Int] = []
        var titles: [String] = []
        var content = Data()
        var cover: Data?
    }

    private struct Cursor {
        let data: Data
        var position: Int

        var remaining: Int { data.count - position }

        mutating func readByte() throws -> UInt8 {
            guard position < data.count else { throw UmdBookError.truncated }
            let value = data[data.startIndex + position]
            position += 1
            return value
        }

        mutating func readUInt16LE() throws -> Int {
            let low = Int(try readByte())
            let high = Int(try readByte())
            return low | (high << 8)
        }

        mutating func readUInt32LE() throws -> Int {
            let b0 = Int(try readByte())
            let b1 = Int(try readByte())
            let b2 = Int(try readByte())
            let b3 = Int(try readByte())
            return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
        }

        mutating func readData(_ count: Int) throws -> Data {
            guard count >= 0, count <= remaining else { throw UmdBookError.truncated }
            let start = data.startIndex + position
            position += count
            return data.subdata(in: start..<(start + count))
        }
    }

    private static func parse(_ data: Data) throws -> ParseResult {
        var cursor = Cursor(data: data, position: 4)
        var result = ParseResult()
        var previousType = -1
        var mainCheck = -1

        var marker = try cursor.readByte()
        while marker == 0x23 {
            guard cursor.remaining >= 4 else { throw UmdBookError.truncated }
            let segType = try cursor.readUInt16LE()
            _ = try cursor.readByte()
            let rawLength = Int(try cursor.readByte())
            let length = rawLength - 5
            guard length >= 0, length <= cursor.remaining else { throw UmdBookError.truncated }
            let payloadStart = cursor.position
            let payloadEnd = payloadStart + length

            switch segType {
            case 1:
                result.metadata.umdType = Int(try cursor.readByte())
            case 2:
                result.metadata.title = decodeMetadata(try cursor.readData(length))
            case 3:
                result.metadata.author = decodeMetadata(try cursor.readData(length))
            case 4:
                result.metadata.year = decodeMetadata(try cursor.readData(length))
            case 5:
                result.metadata.month = decodeMetadata(try cursor.readData(length))
            case 6:
                result.metadata.day = decodeMetadata(try cursor.readData(length))
            case 7:
                result.metadata.kind = decodeMetadata(try cursor.readData(length))
            case 8:
                result.metadata.publisher = decodeMetadata(try cursor.readData(length))
            case 9:
                result.metadata.retailer = decodeMetadata(try cursor.readData(length))
            case 11:
                result.metadata.declaredContentLength = try cursor.readUInt32LE()
            case 12:
                result.metadata.declaredFileLength = try cursor.readUInt32LE()
            case 129, 131, 132:
                mainCheck = try cursor.readUInt32LE()
            case 130:
                _ = try cursor.readByte()
                mainCheck = try cursor.readUInt32LE()
            case 135:
                _ = try cursor.readByte()
                _ = try cursor.readByte()
                _ = try cursor.readUInt32LE()
            default:
                break
            }
            cursor.position = payloadEnd

            var effectiveType = segType
            if segType == 241 || segType == 10 { effectiveType = previousType }

            while cursor.remaining > 0 {
                let next = data[data.startIndex + cursor.position]
                guard next == 0x24 else { break }
                cursor.position += 1
                let check = try cursor.readUInt32LE()
                let totalLength = try cursor.readUInt32LE()
                let payloadLength = totalLength - 9
                guard payloadLength >= 0, payloadLength <= cursor.remaining else { throw UmdBookError.truncated }
                let start = cursor.position
                let end = start + payloadLength

                switch effectiveType {
                case 130:
                    if payloadLength > 0 {
                        guard payloadLength <= maximumCoverBytes else { throw UmdBookError.resourceTooLarge }
                        if result.cover == nil {
                            result.cover = data.subdata(in: (data.startIndex + start)..<(data.startIndex + end))
                        }
                    }
                case 131:
                    guard payloadLength % 4 == 0 else { throw UmdBookError.invalidOffset }
                    let count = payloadLength / 4
                    guard count <= maximumChapterCount else { throw UmdBookError.resourceTooLarge }
                    result.offsets.reserveCapacity(count)
                    for _ in 0..<count {
                        result.offsets.append(try cursor.readUInt32LE())
                    }
                case 132:
                    if check == mainCheck {
                        let count = result.offsets.count
                        result.titles.reserveCapacity(count)
                        for _ in 0..<count {
                            let byteCount = Int(try cursor.readByte())
                            let titleData = try cursor.readData(byteCount)
                            result.titles.append((try? decodeText(titleData)) ?? "")
                        }
                    } else {
                        guard payloadLength <= maximumChunkBytes else { throw UmdBookError.resourceTooLarge }
                        let compressed = data.subdata(in: (data.startIndex + start)..<(data.startIndex + end))
                        let inflated = try inflateZlib(compressed)
                        guard result.content.count + inflated.count <= maximumContentBytes else {
                            throw UmdBookError.resourceTooLarge
                        }
                        result.content.append(inflated)
                    }
                default:
                    break
                }
                cursor.position = end
            }

            previousType = effectiveType
            guard cursor.remaining > 0 else { break }
            marker = try cursor.readByte()
        }
        return result
    }

    // MARK: - Text Decoding

    private static func decodeMetadata(_ data: Data) -> String? {
        var bytes = [UInt8](data)
        while bytes.last == 0 { bytes.removeLast() }
        while bytes.first == 0 { bytes.removeFirst() }
        guard !bytes.isEmpty, bytes.count % 2 == 0 else { return nil }
        guard let text = String(data: Data(bytes), encoding: .utf16LittleEndian) else { return nil }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func decodeText(_ data: Data) throws -> String {
        guard data.count % 2 == 0 else { throw UmdBookError.corruptedText }
        let base = data.startIndex
        var units = [UInt16](repeating: 0, count: data.count / 2)
        for index in units.indices {
            let low = UInt16(data[base + index * 2])
            let high = UInt16(data[base + index * 2 + 1])
            units[index] = low | (high << 8)
        }
        var index = 0
        while index < units.count {
            let unit = units[index]
            if unit >= 0xD800 && unit <= 0xDBFF {
                guard index + 1 < units.count,
                      units[index + 1] >= 0xDC00, units[index + 1] <= 0xDFFF else {
                    throw UmdBookError.corruptedText
                }
                index += 2
            } else if unit >= 0xDC00 && unit <= 0xDFFF {
                throw UmdBookError.corruptedText
            } else {
                index += 1
            }
        }
        let text = String(decoding: units, as: UTF16.self)
        guard !text.unicodeScalars.contains("\u{FFFD}") else { throw UmdBookError.corruptedText }
        return text.replacingOccurrences(of: "\u{2029}", with: "\n")
    }

    // MARK: - zlib / raw DEFLATE

    static func inflateZlib(_ compressed: Data) throws -> Data {
        guard compressed.count >= 6 else { throw UmdBookError.corruptedText }
        let base = compressed.startIndex
        let cmf = UInt32(compressed[base])
        let flg = UInt32(compressed[base + 1])
        guard cmf & 0x0F == 8 else { throw UmdBookError.unsupportedCompression }
        guard (cmf << 8 | flg) % 31 == 0 else { throw UmdBookError.corruptedText }
        guard flg & 0x20 == 0 else { throw UmdBookError.unsupportedCompression }
        let payload = compressed.subdata(in: (base + 2)..<(compressed.endIndex - 4))
        let end = compressed.endIndex
        let expected = (UInt32(compressed[end - 4]) << 24)
            | (UInt32(compressed[end - 3]) << 16)
            | (UInt32(compressed[end - 2]) << 8)
            | UInt32(compressed[end - 1])
        let inflated = try inflateRawDeflate(payload, limit: maximumChunkBytes)
        guard adler32(inflated) == expected else { throw UmdBookError.corruptedText }
        return inflated
    }

    static func inflateRawDeflate(_ input: Data, limit: Int) throws -> Data {
        let bufferSize = 64 * 1_024
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { destination.deallocate() }
        var stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw UmdBookError.corruptedText
        }
        defer { compression_stream_destroy(stream) }

        var output = Data()
        output.reserveCapacity(min(limit, max(input.count * 3, 1_024)))
        var failure: UmdBookError?

        input.withUnsafeBytes { raw in
            guard let baseAddress = raw.bindMemory(to: UInt8.self).baseAddress else {
                failure = .corruptedText
                return
            }
            stream.pointee.src_ptr = baseAddress
            stream.pointee.src_size = input.count
            stream.pointee.dst_ptr = destination
            stream.pointee.dst_size = bufferSize
            while true {
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = bufferSize - stream.pointee.dst_size
                if produced > 0 {
                    if output.count + produced > limit {
                        failure = .resourceTooLarge
                        return
                    }
                    output.append(destination, count: produced)
                }
                if status == COMPRESSION_STATUS_END { return }
                if status != COMPRESSION_STATUS_OK {
                    failure = .corruptedText
                    return
                }
                if produced == 0 && stream.pointee.src_size == 0 {
                    failure = .corruptedText
                    return
                }
                stream.pointee.dst_ptr = destination
                stream.pointee.dst_size = bufferSize
            }
        }
        if let failure { throw failure }
        return output
    }

    static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        let modulus: UInt32 = 65_521
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var index = 0
            while index < bytes.count {
                let end = min(index + 5_552, bytes.count)
                while index < end {
                    a &+= UInt32(bytes[index])
                    b &+= a
                    index += 1
                }
                a %= modulus
                b %= modulus
            }
        }
        return (b << 16) | a
    }

    // MARK: - Cover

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
}
