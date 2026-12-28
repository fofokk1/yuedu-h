import Foundation

public struct SearchBook: Codable, Hashable, Identifiable, Sendable {
    public var bookURL: String
    public var origin: String
    public var originName: String
    public var type: Int
    public var name: String
    public var author: String
    public var kind: String?
    public var coverURL: String?
    public var intro: String?
    public var wordCount: String?
    public var latestChapterTitle: String?
    public var tocURL: String
    public var time: Int64
    public var originOrder: Int
    public var chapterWordCountText: String?
    public var chapterWordCount: Int
    public var respondTime: Int
    public var origins: Set<String>
    public var variables: [String: String]
    /// Response body this search result was parsed from. Legado keeps it on the
    /// search result (`@Ignore`) so adding the book can reuse the page instead of
    /// requesting the detail URL again. Transient: never encoded or persisted.
    public var infoHtml: String?
    /// TOC page body carried over from a detail parse that ran on the book's
    /// own page (`Book.toSearchBook()`). Transient like `infoHtml`; only valid
    /// when `tocURL == bookURL`.
    public var tocHtml: String?

    public var id: String { bookURL }

    /// Value equality covers every persisted field so search results publish
    /// again when merged metadata (origins, name, cover, ...) changes: the
    /// search model skips republishing while `books == visible`. `infoHtml`
    /// and `tocHtml` are transient parse caches and are excluded from both
    /// equality and hashing.
    public static func == (lhs: SearchBook, rhs: SearchBook) -> Bool {
        lhs.bookURL == rhs.bookURL
            && lhs.origin == rhs.origin
            && lhs.originName == rhs.originName
            && lhs.type == rhs.type
            && lhs.name == rhs.name
            && lhs.author == rhs.author
            && lhs.kind == rhs.kind
            && lhs.coverURL == rhs.coverURL
            && lhs.intro == rhs.intro
            && lhs.wordCount == rhs.wordCount
            && lhs.latestChapterTitle == rhs.latestChapterTitle
            && lhs.tocURL == rhs.tocURL
            && lhs.time == rhs.time
            && lhs.originOrder == rhs.originOrder
            && lhs.chapterWordCountText == rhs.chapterWordCountText
            && lhs.chapterWordCount == rhs.chapterWordCount
            && lhs.respondTime == rhs.respondTime
            && lhs.origins == rhs.origins
            && lhs.variables == rhs.variables
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(bookURL)
        hasher.combine(origin)
        hasher.combine(originName)
        hasher.combine(type)
        hasher.combine(name)
        hasher.combine(author)
        hasher.combine(kind)
        hasher.combine(coverURL)
        hasher.combine(intro)
        hasher.combine(wordCount)
        hasher.combine(latestChapterTitle)
        hasher.combine(tocURL)
        hasher.combine(time)
        hasher.combine(originOrder)
        hasher.combine(chapterWordCountText)
        hasher.combine(chapterWordCount)
        hasher.combine(respondTime)
        hasher.combine(origins)
        hasher.combine(variables)
    }

    public var variable: String? {
        get {
            guard !variables.isEmpty, let data = try? JSONEncoder().encode(variables) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        set {
            guard let newValue, let data = newValue.data(using: .utf8) else { variables = [:]; return }
            variables = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
    }

    public init(
        bookURL: String,
        origin: String,
        originName: String,
        type: Int,
        name: String,
        author: String = ""
    ) {
        self.bookURL = bookURL
        self.origin = origin
        self.originName = originName
        self.type = type
        self.name = name
        self.author = author
        tocURL = ""
        time = Int64(Date().timeIntervalSince1970 * 1_000)
        originOrder = 0
        chapterWordCountText = nil
        chapterWordCount = -1
        respondTime = -1
        origins = [origin]
        variables = [:]
        infoHtml = nil
        tocHtml = nil
    }

    private enum CodingKeys: String, CodingKey {
        case bookUrl, origin, originName, type, name, author, kind, coverUrl, intro, wordCount
        case latestChapterTitle, tocUrl, time, variable, originOrder, chapterWordCountText
        case chapterWordCount, respondTime
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        bookURL = try value.decodeIfPresent(String.self, forKey: .bookUrl) ?? ""
        origin = try value.decodeIfPresent(String.self, forKey: .origin) ?? ""
        originName = try value.decodeIfPresent(String.self, forKey: .originName) ?? ""
        type = try value.decodeIfPresent(Int.self, forKey: .type) ?? 0
        name = try value.decodeIfPresent(String.self, forKey: .name) ?? ""
        author = try value.decodeIfPresent(String.self, forKey: .author) ?? ""
        kind = try value.decodeIfPresent(String.self, forKey: .kind)
        coverURL = try value.decodeIfPresent(String.self, forKey: .coverUrl)
        intro = try value.decodeIfPresent(String.self, forKey: .intro)
        wordCount = try value.decodeIfPresent(String.self, forKey: .wordCount)
        latestChapterTitle = try value.decodeIfPresent(String.self, forKey: .latestChapterTitle)
        tocURL = try value.decodeIfPresent(String.self, forKey: .tocUrl) ?? ""
        time = try value.decodeIfPresent(Int64.self, forKey: .time) ?? 0
        originOrder = try value.decodeIfPresent(Int.self, forKey: .originOrder) ?? 0
        chapterWordCountText = try value.decodeIfPresent(String.self, forKey: .chapterWordCountText)
        chapterWordCount = try value.decodeIfPresent(Int.self, forKey: .chapterWordCount) ?? -1
        respondTime = try value.decodeIfPresent(Int.self, forKey: .respondTime) ?? -1
        origins = [origin]
        let rawVariable = try value.decodeIfPresent(String.self, forKey: .variable)
        variables = rawVariable.flatMap { raw in
            try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8))
        } ?? [:]
        infoHtml = nil
        tocHtml = nil
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.container(keyedBy: CodingKeys.self)
        try value.encode(bookURL, forKey: .bookUrl)
        try value.encode(origin, forKey: .origin)
        try value.encode(originName, forKey: .originName)
        try value.encode(type, forKey: .type)
        try value.encode(name, forKey: .name)
        try value.encode(author, forKey: .author)
        try value.encodeIfPresent(kind, forKey: .kind)
        try value.encodeIfPresent(coverURL, forKey: .coverUrl)
        try value.encodeIfPresent(intro, forKey: .intro)
        try value.encodeIfPresent(wordCount, forKey: .wordCount)
        try value.encodeIfPresent(latestChapterTitle, forKey: .latestChapterTitle)
        try value.encode(tocURL, forKey: .tocUrl)
        try value.encode(time, forKey: .time)
        try value.encodeIfPresent(variable, forKey: .variable)
        try value.encode(originOrder, forKey: .originOrder)
        try value.encodeIfPresent(chapterWordCountText, forKey: .chapterWordCountText)
        try value.encode(chapterWordCount, forKey: .chapterWordCount)
        try value.encode(respondTime, forKey: .respondTime)
    }
}
