import CoreGraphics
import Foundation
import ImageIO
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public enum PDFBookError: Error, LocalizedError, Sendable {
    case invalidPDF
    case encryptedPDF
    case noPages
    case pageOutOfRange
    case invalidPageSize
    case renderFailed
    case unsupportedPlatform

    public var errorDescription: String? {
        switch self {
        case .invalidPDF: "PDF 文件已损坏或不是有效的 PDF 文档"
        case .encryptedPDF: "暂不支持加密或受密码保护的 PDF"
        case .noPages: "PDF 文档中没有可阅读的页面"
        case .pageOutOfRange: "PDF 页码超出范围"
        case .invalidPageSize: "PDF 页面尺寸无效"
        case .renderFailed: "无法渲染 PDF 页面"
        case .unsupportedPlatform: "当前平台不支持 PDF 渲染"
        }
    }
}

/// Reads a local `.pdf` on demand with PDFKit. Pages are grouped into synthetic
/// chapters (`pageSize` pages each) whose content is a list of
/// `legado-pdf://page?index=N` image addresses. `ChapterImageLoader` renders
/// those addresses to PNG, so PDF books reuse the comic/picture reader path
/// (paging, zoom, caching) without copying the document anywhere.
public struct PDFBook {
    public static let pageImageScheme = "legado-pdf"
    public static let pageSize = 10

    /// Longest side of a rendered page bitmap.
    private static let maximumPixelSize = 2_400.0
    /// Small pages are upscaled for retina screens, but never beyond this factor.
    private static let maximumUpscale = 2.0
    /// Upper bound for one rendered page bitmap (ARGB, 4 bytes per pixel ~ 32 MB).
    private static let maximumPixelCount = 8_000_000.0
    private static let coverPixelSize = 480.0

    public let pageCount: Int

    #if canImport(PDFKit)
    private let document: PDFDocument
    #endif

    public init(url: URL) throws {
        #if canImport(PDFKit)
        guard let document = PDFDocument(url: url) else { throw PDFBookError.invalidPDF }
        // `isEncrypted` alone is not fatal: PDFs with an empty user password
        // are already unlocked here. Only a document that still needs a
        // password cannot be rendered.
        guard !document.isLocked else { throw PDFBookError.encryptedPDF }
        guard document.pageCount > 0 else { throw PDFBookError.noPages }
        self.document = document
        self.pageCount = document.pageCount
        #else
        throw PDFBookError.unsupportedPlatform
        #endif
    }

    // MARK: - Book Report / Chapters

    public func report(url: URL, originalName: String) throws -> LocalBookImportReport {
        let stem = (originalName as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var book = Book(bookUrl: url.absoluteString, name: stem.isEmpty ? "未命名 PDF" : stem,
                        author: "", origin: "local")
        book.originName = originalName
        book.type = 2
        book.canUpdate = false
        var config = BookReadConfig()
        config.useReplaceRule = false
        config.imageStyle = "FULL"
        book.readConfig = config
        if let thumbnail = coverThumbnail() {
            book.coverUrl = "data:image/png;base64,\(thumbnail.base64EncodedString())"
        }
        let chapters = chapters(book: book)
        book.totalChapterNum = chapters.count
        book.latestChapterTitle = chapters.last?.title
        book.wordCount = "\(pageCount) 页"
        return LocalBookImportReport(book: book, chapters: chapters)
    }

    public func chapters(book: Book) -> [BookChapter] {
        let total = (pageCount + Self.pageSize - 1) / Self.pageSize
        return (0..<total).map { index in
            let start = index * Self.pageSize
            let pages = min(Self.pageSize, pageCount - start)
            var chapter = BookChapter(
                url: Self.chapterURL(index: index),
                title: "分段\(index + 1)",
                bookUrl: book.bookUrl,
                index: index
            )
            chapter.wordCount = "\(pages) 页"
            return chapter
        }
    }

    public func content(book: Book, chapter: BookChapter) throws -> ChapterContentReport {
        guard chapter.index >= 0 else { throw PDFBookError.pageOutOfRange }
        let start = chapter.index * Self.pageSize
        guard start < pageCount else { throw PDFBookError.pageOutOfRange }
        let end = min(start + Self.pageSize, pageCount)
        let body = (start..<end).map { page in
            ChapterImageParser.markup(for: Self.imageAddress(forPage: page))
        }.joined(separator: "\n")
        return ChapterContentReport(title: chapter.title, content: body, pagesVisited: 1)
    }

    // MARK: - Rendering

    public func coverThumbnail() -> Data? {
        try? readPageData(index: 0, maximumPixelSize: Self.coverPixelSize)
    }

    public func readPageData(index: Int) throws -> Data {
        try readPageData(index: index, maximumPixelSize: Self.maximumPixelSize)
    }

    private func readPageData(index: Int, maximumPixelSize: Double) throws -> Data {
        #if canImport(PDFKit)
        guard index >= 0, index < pageCount else { throw PDFBookError.pageOutOfRange }
        guard let page = document.page(at: index) else { throw PDFBookError.pageOutOfRange }
        let image = try Self.render(page, maximumPixelSize: maximumPixelSize)
        guard let data = Self.pngData(from: image) else { throw PDFBookError.renderFailed }
        return data
        #else
        throw PDFBookError.unsupportedPlatform
        #endif
    }

    #if canImport(PDFKit)
    private static func render(_ page: PDFPage, maximumPixelSize: Double) throws -> CGImage {
        let bounds = page.bounds(for: .cropBox)
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else {
            throw PDFBookError.invalidPageSize
        }
        let rotated = page.rotation % 180 != 0
        let width = Double(rotated ? bounds.height : bounds.width)
        let height = Double(rotated ? bounds.width : bounds.height)
        let target = targetSize(width: width, height: height, maximumPixelSize: maximumPixelSize)
        #if canImport(UIKit)
        guard let image = page.thumbnail(of: target, for: .cropBox).cgImage else {
            throw PDFBookError.renderFailed
        }
        #elseif canImport(AppKit)
        let thumbnail = page.thumbnail(of: target, for: .cropBox)
        guard let image = thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw PDFBookError.renderFailed
        }
        #else
        throw PDFBookError.unsupportedPlatform
        #endif
        return image
    }
    #endif

    private static func targetSize(width: Double, height: Double, maximumPixelSize: Double) -> CGSize {
        let longest = max(width, height)
        var scale = longest > 0 ? maximumPixelSize / longest : 1
        scale = min(scale, maximumUpscale)
        let pixelCount = width * height * scale * scale
        if pixelCount > maximumPixelCount { scale *= (maximumPixelCount / pixelCount).squareRoot() }
        return CGSize(width: max(1, (width * scale).rounded()), height: max(1, (height * scale).rounded()))
    }

    private static func pngData(from image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    // MARK: - Address Encoding / Decoding

    public static func imageAddress(forPage index: Int) -> String {
        var components = URLComponents()
        components.scheme = pageImageScheme
        components.host = "page"
        components.queryItems = [URLQueryItem(name: "index", value: String(index))]
        return components.string ?? "\(pageImageScheme)://page?index=\(index)"
    }

    public static func pageIndex(fromImageAddress address: String) -> Int? {
        guard let components = URLComponents(string: address),
              components.scheme?.lowercased() == pageImageScheme,
              components.host == "page",
              let raw = components.queryItems?.first(where: { $0.name == "index" })?.value,
              let index = Int(raw), index >= 0 else {
            return nil
        }
        return index
    }

    public static func chapterURL(index: Int) -> String {
        "\(pageImageScheme)://chapter/\(index)"
    }
}

/// Caches open `PDFDocument`s so paging through a chapter does not re-parse the
/// file for every page; entries are validated against file size and
/// modification date, matching `ComicArchiveImageStore`.
public actor PDFBookImageStore {
    public static let shared = PDFBookImageStore()

    private struct CachedPDF {
        let book: PDFBook
        let fileSize: Int64
        let modifiedAt: Date?
        var lastUsed: UInt64
    }

    private var cache: [URL: CachedPDF] = [:]
    private var clock: UInt64 = 0
    private let capacity = 4

    public func imageData(forPage index: Int, in pdfURL: URL) throws -> Data {
        let values = try pdfURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(values.fileSize ?? 0)
        let modified = values.contentModificationDate
        clock &+= 1

        if var existing = cache[pdfURL], existing.fileSize == size, existing.modifiedAt == modified {
            existing.lastUsed = clock
            cache[pdfURL] = existing
            return try existing.book.readPageData(index: index)
        }

        let book = try PDFBook(url: pdfURL)
        if cache.count >= capacity, let oldest = cache.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            cache.removeValue(forKey: oldest)
        }
        cache[pdfURL] = CachedPDF(book: book, fileSize: size, modifiedAt: modified, lastUsed: clock)
        return try book.readPageData(index: index)
    }

    public func invalidate(url: URL) {
        cache.removeValue(forKey: url)
    }
}
