import Foundation

/// A book file stored inside the fixed `LegadoLibrary` WebDAV collection.
public struct WebDAVLibraryEntry: Identifiable, Hashable, Sendable {
    public let fileName: String
    public let href: String
    public let sizeBytes: Int64
    public let lastModified: Date?

    public var id: String { fileName }

    public init(fileName: String, href: String, sizeBytes: Int64, lastModified: Date?) {
        self.fileName = fileName
        self.href = href
        self.sizeBytes = sizeBytes
        self.lastModified = lastModified
    }
}

/// What to do when the cloud collection already contains a file with the same name.
public enum WebDAVLibraryConflictPolicy: String, CaseIterable, Codable, Sendable {
    case rename
    case overwrite
    case skip

    public var title: String {
        switch self {
        case .rename: return "自动重命名保留两者"
        case .overwrite: return "覆盖云端文件"
        case .skip: return "跳过同名文件"
        }
    }
}

public struct WebDAVLibraryUploadResult: Equatable, Sendable {
    /// The name the file ends up with on the server (the original name when skipped).
    public let fileName: String
    public let originalFileName: String
    public let skipped: Bool

    public init(fileName: String, originalFileName: String, skipped: Bool) {
        self.fileName = fileName
        self.originalFileName = originalFileName
        self.skipped = skipped
    }
}

public enum WebDAVLibraryError: LocalizedError, Equatable, Sendable {
    case unsupportedFormat(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let name):
            return "不支持的书籍格式：\(name)。支持 TXT、EPUB、PDF、MOBI、AZW、UMD、CBZ、ZIP。"
        }
    }
}

/// Remote book library built on WebDAV (`PROPFIND` / `MKCOL` / `PUT` / `GET` / `DELETE`).
/// Books live in the fixed `LegadoLibrary` collection so they never mix with
/// automatic backup archives and reading-progress files.
public struct WebDAVLibraryClient: Sendable {
    public static let remoteDirectoryName = "LegadoLibrary"

    private static let propfindBody = Data("""
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:">
      <d:prop>
        <d:resourcetype/>
        <d:getcontentlength/>
        <d:getlastmodified/>
        <d:getetag/>
      </d:prop>
    </d:propfind>
    """.utf8)

    private let transport: any HTTPTransport
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 45) {
        self.init(transport: WebDAVSessionTransport(), timeout: timeout)
    }

    public init(transport: any HTTPTransport, timeout: TimeInterval = 45) {
        self.transport = transport
        self.timeout = timeout
    }

    public func testConnection(credentials: WebDAVCredentials) async throws {
        let endpoint = try makeEndpoint(credentials: credentials)
        let response = try await send(
            method: "PROPFIND",
            url: endpoint.baseURL,
            credentials: credentials,
            headers: [
                "Depth": "0",
                "Content-Type": "application/xml; charset=utf-8"
            ],
            body: Self.propfindBody
        )
        try validateStatus(response.statusCode, allowed: [200, 204, 207], context: endpoint.baseURL.path)
    }

    /// Creates the `LegadoLibrary` collection when it does not exist yet.
    public func ensureDirectory(credentials: WebDAVCredentials) async throws {
        let endpoint = try makeEndpoint(credentials: credentials)
        let directoryURL = endpoint.directoryURL
        let probe = try await send(
            method: "PROPFIND",
            url: directoryURL,
            credentials: credentials,
            headers: ["Depth": "0"],
            body: nil
        )
        if [200, 204, 207].contains(probe.statusCode) { return }
        try validateStatus(probe.statusCode, allowed: [404], context: directoryURL.path)
        let created = try await send(
            method: "MKCOL",
            url: directoryURL,
            credentials: credentials,
            headers: [:],
            body: nil
        )
        // 405 Method Not Allowed is the standard answer when the collection already exists.
        try validateStatus(created.statusCode, allowed: [200, 201, 204, 405], context: directoryURL.path)
    }

    /// Lists the book files directly inside the cloud collection. A missing
    /// collection is reported as an empty library rather than an error.
    public func list(credentials: WebDAVCredentials) async throws -> [WebDAVLibraryEntry] {
        let endpoint = try makeEndpoint(credentials: credentials)
        let directoryURL = endpoint.directoryURL
        let response = try await send(
            method: "PROPFIND",
            url: directoryURL,
            credentials: credentials,
            headers: [
                "Depth": "1",
                "Content-Type": "application/xml; charset=utf-8"
            ],
            body: Self.propfindBody
        )
        if response.statusCode == 404 { return [] }
        try validateStatus(response.statusCode, allowed: [200, 207], context: directoryURL.path)
        return try WebDAVPropfindParser.parseLibraryEntries(from: response.data, directoryPath: directoryURL.path)
    }

    /// Uploads a local book into the cloud collection. The file name is
    /// validated against the formats the reader can open, and conflicts are
    /// resolved with `If-None-Match` so two devices uploading at once never
    /// silently overwrite each other unless `.overwrite` was requested.
    public func upload(
        fileURL: URL,
        remoteFileName: String? = nil,
        conflictPolicy: WebDAVLibraryConflictPolicy = .rename,
        credentials: WebDAVCredentials
    ) async throws -> WebDAVLibraryUploadResult {
        let originalName = try Self.validatedFileName(remoteFileName ?? fileURL.lastPathComponent)
        try await ensureDirectory(credentials: credentials)
        let endpoint = try makeEndpoint(credentials: credentials)
        let entries = try await list(credentials: credentials)
        var existing = Set(entries.map(\.fileName))

        if existing.contains(originalName), conflictPolicy == .skip {
            return WebDAVLibraryUploadResult(fileName: originalName, originalFileName: originalName, skipped: true)
        }

        var candidate = originalName
        if existing.contains(originalName), conflictPolicy == .rename {
            candidate = Self.availableName(for: originalName, existing: existing)
        }

        let maxAttempts = conflictPolicy == .overwrite ? 1 : 4
        for _ in 0..<maxAttempts {
            let destination = try endpoint.fileURL(named: candidate)
            var headers = ["Content-Type": "application/octet-stream"]
            if conflictPolicy != .overwrite { headers["If-None-Match"] = "*" }
            var request = makeRequest(method: "PUT", url: destination, credentials: credentials, headers: headers)
            let status: Int
            if let session = transport as? WebDAVSessionTransport {
                status = try await session.upload(fileURL, for: request)
            } else {
                request.httpBody = try Data(contentsOf: fileURL, options: .mappedIfSafe)
                status = try await send(request).statusCode
            }
            if status == 412, conflictPolicy != .overwrite {
                // Another client created the file after our listing.
                if conflictPolicy == .skip {
                    return WebDAVLibraryUploadResult(fileName: originalName, originalFileName: originalName, skipped: true)
                }
                existing.insert(candidate)
                candidate = Self.availableName(for: originalName, existing: existing)
                continue
            }
            try validateStatus(status, allowed: [200, 201, 204], context: candidate)
            return WebDAVLibraryUploadResult(fileName: candidate, originalFileName: originalName, skipped: false)
        }
        throw WebDAVError.unexpectedStatus(412, "云端文件名冲突，请重试")
    }

    /// Downloads a book from the cloud collection into `destination`.
    /// The transfer is streamed to disk when the default transport is used.
    public func download(
        remoteFileName: String,
        credentials: WebDAVCredentials,
        to destination: URL
    ) async throws -> URL {
        let endpoint = try makeEndpoint(credentials: credentials)
        let source = try endpoint.fileURL(named: remoteFileName)
        let request = makeRequest(method: "GET", url: source, credentials: credentials, headers: [:])
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let session = transport as? WebDAVSessionTransport {
            let (file, status) = try await session.download(for: request)
            defer { try? manager.removeItem(at: file) }
            try validateStatus(status, allowed: [200], context: remoteFileName)
            if manager.fileExists(atPath: destination.path) {
                _ = try manager.replaceItemAt(destination, withItemAt: file)
            } else {
                try manager.moveItem(at: file, to: destination)
            }
        } else {
            let response = try await send(request)
            try validateStatus(response.statusCode, allowed: [200], context: remoteFileName)
            try response.data.write(to: destination, options: .atomic)
        }
        return destination
    }

    public func delete(remoteFileName: String, credentials: WebDAVCredentials) async throws {
        let endpoint = try makeEndpoint(credentials: credentials)
        let target = try endpoint.fileURL(named: remoteFileName)
        let response = try await send(
            method: "DELETE",
            url: target,
            credentials: credentials,
            headers: [:],
            body: nil
        )
        try validateStatus(response.statusCode, allowed: [200, 202, 204, 404], context: remoteFileName)
    }

    /// Returns the trimmed file name after rejecting path separators, control
    /// characters and formats the reader cannot open.
    public static func validatedFileName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet(charactersIn: #"\/:*?"<>|"#).union(.controlCharacters)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", trimmed.count <= 200,
              trimmed.unicodeScalars.allSatisfy({ !forbidden.contains($0) }) else {
            throw WebDAVError.invalidAddress("远端文件名非法：\(raw)")
        }
        let ext = (trimmed as NSString).pathExtension.lowercased()
        guard LocalBookService.supportedExtensions.contains(ext) else {
            throw WebDAVLibraryError.unsupportedFormat(trimmed)
        }
        return trimmed
    }

    /// Picks `name.ext`, `name (2).ext`, `name (3).ext`… until the name is free.
    public static func availableName(for fileName: String, existing: Set<String>) -> String {
        guard existing.contains(fileName) else { return fileName }
        let ext = (fileName as NSString).pathExtension
        let base = ext.isEmpty ? fileName : String(fileName.dropLast(ext.count + 1))
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            if !existing.contains(candidate) { return candidate }
            index += 1
        }
    }

    private func makeEndpoint(credentials: WebDAVCredentials) throws -> WebDAVEndpoint {
        try WebDAVEndpoint(serverURL: credentials.serverURL, remoteDirectory: Self.remoteDirectoryName)
    }

    private func send(
        method: String,
        url: URL,
        credentials: WebDAVCredentials,
        headers: [String: String],
        body: Data?
    ) async throws -> HTTPResponse {
        var request = makeRequest(method: method, url: url, credentials: credentials, headers: headers)
        request.httpBody = body
        return try await send(request)
    }

    private func makeRequest(method: String, url: URL, credentials: WebDAVCredentials, headers: [String: String]) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        let rawAuth = "\(credentials.username):\(credentials.password)"
        let encoded = Data(rawAuth.utf8).base64EncodedString()
        request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        request.setValue("Legado-iOS/WebDAV", forHTTPHeaderField: "User-Agent")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> HTTPResponse {
        do {
            return try await transport.data(for: request)
        } catch HTTPClientError.statusResponse(let response) {
            return response
        }
    }

    private func validateStatus(_ status: Int, allowed: Set<Int>, context: String) throws {
        if allowed.contains(status) { return }
        switch status {
        case 401, 403:
            throw WebDAVError.unauthorized
        case 404:
            throw WebDAVError.notFound(context)
        case 507:
            throw WebDAVError.insufficientStorage
        default:
            throw WebDAVError.unexpectedStatus(status, context)
        }
    }
}
