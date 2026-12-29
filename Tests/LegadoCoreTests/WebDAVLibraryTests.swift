import Foundation
import Testing
@testable import LegadoCore

private actor WebDAVLibraryMockServer: HTTPTransport {
    var directories: Set<String>
    var files: [String: Data]
    var modifiedAt: [String: Date]
    let expectedAuth: String
    private(set) var requests: [(method: String, path: String)] = []
    var conflictNextPut = false

    init(username: String, password: String, directories: Set<String> = ["/dav/"]) {
        self.expectedAuth = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        self.directories = directories
        self.files = [:]
        self.modifiedAt = [:]
    }

    func seed(_ path: String, contents: String) {
        files[path] = Data(contents.utf8)
        modifiedAt[path] = Date(timeIntervalSince1970: 1_700_000_000)
    }

    func addDirectory(_ path: String) {
        directories.insert(path)
    }

    func setConflictNextPut() {
        conflictNextPut = true
    }

    func storedText(_ path: String) -> String? {
        files[path].map { String(decoding: $0, as: UTF8.self) }
    }

    func recordedMethods() -> [String] {
        requests.map(\.method)
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        guard let url = request.url else { throw HTTPClientError.nonHTTPResponse }
        let method = request.httpMethod ?? "GET"
        let path = url.path.isEmpty ? "/" : url.path
        requests.append((method, path))

        if request.value(forHTTPHeaderField: "Authorization") != expectedAuth {
            return HTTPResponse(data: Data(), statusCode: 401, headers: [:], finalURL: url)
        }

        switch method {
        case "PROPFIND":
            let dirPath = path.hasSuffix("/") ? path : path + "/"
            guard directories.contains(dirPath) else {
                return HTTPResponse(data: Data(), statusCode: 404, headers: [:], finalURL: url)
            }
            let depth = request.value(forHTTPHeaderField: "Depth") ?? "1"
            let xml = buildMultistatus(directory: dirPath, includeChildren: depth != "0")
            return HTTPResponse(data: Data(xml.utf8), statusCode: 207, headers: ["Content-Type": "application/xml"], finalURL: url)

        case "MKCOL":
            let dirPath = path.hasSuffix("/") ? path : path + "/"
            if directories.contains(dirPath) {
                return HTTPResponse(data: Data(), statusCode: 405, headers: [:], finalURL: url)
            }
            directories.insert(dirPath)
            return HTTPResponse(data: Data(), statusCode: 201, headers: [:], finalURL: url)

        case "PUT":
            let parent = (path as NSString).deletingLastPathComponent + "/"
            guard directories.contains(parent) else {
                return HTTPResponse(data: Data(), statusCode: 409, headers: [:], finalURL: url)
            }
            if conflictNextPut {
                conflictNextPut = false
                return HTTPResponse(data: Data(), statusCode: 412, headers: [:], finalURL: url)
            }
            if request.value(forHTTPHeaderField: "If-None-Match") == "*", files[path] != nil {
                return HTTPResponse(data: Data(), statusCode: 412, headers: [:], finalURL: url)
            }
            files[path] = request.httpBody ?? Data()
            modifiedAt[path] = Date(timeIntervalSince1970: 1_700_000_000)
            return HTTPResponse(data: Data(), statusCode: 201, headers: [:], finalURL: url)

        case "GET":
            guard let data = files[path] else {
                return HTTPResponse(data: Data(), statusCode: 404, headers: [:], finalURL: url)
            }
            return HTTPResponse(data: data, statusCode: 200, headers: [:], finalURL: url)

        case "DELETE":
            files.removeValue(forKey: path)
            return HTTPResponse(data: Data(), statusCode: 204, headers: [:], finalURL: url)

        default:
            return HTTPResponse(data: Data(), statusCode: 405, headers: [:], finalURL: url)
        }
    }

    private func buildMultistatus(directory: String, includeChildren: Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"

        var responses = """
        <D:response>
          <D:href>\(directory)</D:href>
          <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
        </D:response>
        """
        guard includeChildren else {
            return "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">\(responses)</D:multistatus>"
        }
        for sub in directories.sorted() where sub != directory && sub.hasPrefix(directory) {
            responses += """
            <D:response>
              <D:href>\(sub)</D:href>
              <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
            </D:response>
            """
        }
        for filePath in files.keys.sorted() where filePath.hasPrefix(directory) {
            let tail = String(filePath.dropFirst(directory.count))
            guard !tail.contains("/") else { continue }
            let href = filePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? filePath
            let size = files[filePath]?.count ?? 0
            let modified = formatter.string(from: modifiedAt[filePath] ?? Date(timeIntervalSince1970: 1_700_000_000))
            responses += """
            <D:response>
              <D:href>\(href)</D:href>
              <D:propstat>
                <D:prop>
                  <D:resourcetype/>
                  <D:getcontentlength>\(size)</D:getcontentlength>
                  <D:getlastmodified>\(modified)</D:getlastmodified>
                </D:prop>
              </D:propstat>
            </D:response>
            """
        }
        return "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">\(responses)</D:multistatus>"
    }
}

private struct WebDAVLibraryThrowingTransport: HTTPTransport {
    let server: WebDAVLibraryMockServer

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let response = try await server.data(for: request)
        guard (200...299).contains(response.statusCode) else { throw HTTPClientError.statusResponse(response) }
        return response
    }
}

struct WebDAVLibraryTests {
    private let credentials = WebDAVCredentials(
        serverURL: "https://dav.example.com/dav/",
        remoteDirectory: WebDAVLibraryClient.remoteDirectoryName,
        username: "reader",
        password: "secret"
    )

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("webdav-library-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - File name validation

    @Test func validatedFileNameTrimsAndAcceptsReaderFormats() throws {
        #expect(try WebDAVLibraryClient.validatedFileName("  三体.txt  ") == "三体.txt")
        for name in ["a.epub", "b.PDF", "c.mobi", "d.azw", "e.umd", "f.cbz", "g.zip"] {
            #expect(try WebDAVLibraryClient.validatedFileName(name) == name)
        }
    }

    @Test func validatedFileNameRejectsTraversalSeparatorsAndUnsupportedFormats() {
        for bad in ["../a.txt", "a/b.txt", "a\\b.txt", "..", ".", "", "  ", "a\u{0007}.txt"] {
            #expect(throws: WebDAVError.invalidAddress("远端文件名非法：\(bad)")) {
                _ = try WebDAVLibraryClient.validatedFileName(bad)
            }
        }
        #expect(throws: WebDAVLibraryError.unsupportedFormat("book.exe")) {
            _ = try WebDAVLibraryClient.validatedFileName("book.exe")
        }
        #expect(throws: WebDAVLibraryError.unsupportedFormat("README")) {
            _ = try WebDAVLibraryClient.validatedFileName("README")
        }
        let tooLong = String(repeating: "a", count: 197) + ".txt"
        #expect(throws: WebDAVError.invalidAddress("远端文件名非法：\(tooLong)")) {
            _ = try WebDAVLibraryClient.validatedFileName(tooLong)
        }
    }

    @Test func availableNameAppendsCounterUntilFree() {
        #expect(WebDAVLibraryClient.availableName(for: "三体.epub", existing: []) == "三体.epub")
        #expect(WebDAVLibraryClient.availableName(for: "三体.epub", existing: ["三体.epub"]) == "三体 (2).epub")
        #expect(WebDAVLibraryClient.availableName(for: "三体.epub", existing: ["三体.epub", "三体 (2).epub"]) == "三体 (3).epub")
        #expect(WebDAVLibraryClient.availableName(for: "notes", existing: ["notes"]) == "notes (2)")
    }

    // MARK: - PROPFIND parsing

    @Test func parseLibraryEntriesKeepsOnlyDirectFilesInsideTheCollection() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/dav/LegadoLibrary/</D:href>
            <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/LegadoLibrary/sub/</D:href>
            <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/LegadoLibrary/sub/nested.txt</D:href>
            <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>10</D:getcontentlength></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/AnotherLibrary/foreign.txt</D:href>
            <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>10</D:getcontentlength></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/LegadoLibrary/%E4%B8%89%E4%BD%93.epub</D:href>
            <D:propstat><D:prop>
              <D:resourcetype/>
              <D:getcontentlength>2048</D:getcontentlength>
              <D:getlastmodified>Fri, 27 Nov 2026 18:00:00 GMT</D:getlastmodified>
            </D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/LegadoLibrary/a.txt</D:href>
            <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>4</D:getcontentlength></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/LegadoLibrary/a.txt</D:href>
            <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>4</D:getcontentlength></D:prop></D:propstat>
          </D:response>
        </D:multistatus>
        """
        let entries = try WebDAVPropfindParser.parseLibraryEntries(
            from: Data(xml.utf8),
            directoryPath: "/dav/LegadoLibrary/"
        )
        #expect(entries.map(\.fileName) == ["a.txt", "三体.epub"])
        #expect(entries.first { $0.fileName == "三体.epub" }?.sizeBytes == 2048)
        #expect(entries.first { $0.fileName == "三体.epub" }?.lastModified != nil)
        #expect(entries.first { $0.fileName == "a.txt" }?.href == "/dav/LegadoLibrary/a.txt")
    }

    @Test func parseLibraryEntriesToleratesRelativeAndBaseRelativeHrefs() throws {
        let xml = """
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>relative.txt</D:href>
            <D:propstat><D:prop><D:resourcetype/></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/LegadoLibrary/base-relative.epub</D:href>
            <D:propstat><D:prop><D:resourcetype/></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/other/LegadoLibrary/elsewhere.txt</D:href>
            <D:propstat><D:prop><D:resourcetype/></D:prop></D:propstat>
          </D:response>
        </D:multistatus>
        """
        let entries = try WebDAVPropfindParser.parseLibraryEntries(
            from: Data(xml.utf8),
            directoryPath: "/dav/LegadoLibrary/"
        )
        #expect(entries.map(\.fileName) == ["base-relative.epub", "relative.txt"])
    }

    @Test func parseLibraryEntriesRejectsHTMLLoginPages() {
        let html = Data("<html><body>Sign in</body></html>".utf8)
        #expect(throws: WebDAVError.malformedListing) {
            _ = try WebDAVPropfindParser.parseLibraryEntries(from: html, directoryPath: "/dav/LegadoLibrary/")
        }
    }

    // MARK: - Listing and directory management

    @Test func listReturnsEmptyWhenTheCollectionDoesNotExistYet() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        let client = WebDAVLibraryClient(transport: server)
        #expect(try await client.list(credentials: credentials).isEmpty)
    }

    @Test func ensureDirectoryCreatesTheCollectionOnce() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        let client = WebDAVLibraryClient(transport: server)
        try await client.ensureDirectory(credentials: credentials)
        try await client.ensureDirectory(credentials: credentials)
        #expect(await server.directories.contains("/dav/LegadoLibrary/"))
        #expect(await server.recordedMethods() == ["PROPFIND", "MKCOL", "PROPFIND"])
    }

    @Test func listSkipsSubdirectoriesAndReportsSizes() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        await server.addDirectory("/dav/")
        await server.addDirectory("/dav/LegadoLibrary/")
        await server.addDirectory("/dav/LegadoLibrary/sub/")
        await server.seed("/dav/LegadoLibrary/sub/nested.txt", contents: "nested")
        await server.seed("/dav/LegadoLibrary/三体.epub", contents: "epub-bytes")
        await server.seed("/dav/LegadoLibrary/a.txt", contents: "abc")
        let client = WebDAVLibraryClient(transport: server)

        let entries = try await client.list(credentials: credentials)
        #expect(entries.map(\.fileName) == ["a.txt", "三体.epub"])
        #expect(entries.first { $0.fileName == "a.txt" }?.sizeBytes == 3)
        #expect(entries.first { $0.fileName == "三体.epub" }?.sizeBytes == 10)
    }

    // MARK: - Upload

    @Test func uploadCreatesCollectionUploadsAndListsTheBook() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        let client = WebDAVLibraryClient(transport: server)
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("三体.txt")
        try Data("hello legado".utf8).write(to: local)

        let result = try await client.upload(fileURL: local, credentials: credentials)
        #expect(result == WebDAVLibraryUploadResult(fileName: "三体.txt", originalFileName: "三体.txt", skipped: false))
        #expect(await server.storedText("/dav/LegadoLibrary/三体.txt") == "hello legado")
        let entries = try await client.list(credentials: credentials)
        #expect(entries.map(\.fileName) == ["三体.txt"])
    }

    @Test func uploadRenamePolicyKeepsBothCopies() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        await server.addDirectory("/dav/LegadoLibrary/")
        await server.seed("/dav/LegadoLibrary/book.txt", contents: "old")
        let client = WebDAVLibraryClient(transport: server)
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("book.txt")
        try Data("new".utf8).write(to: local)

        let result = try await client.upload(fileURL: local, conflictPolicy: .rename, credentials: credentials)
        #expect(result.fileName == "book (2).txt")
        #expect(result.skipped == false)
        #expect(await server.storedText("/dav/LegadoLibrary/book.txt") == "old")
        #expect(await server.storedText("/dav/LegadoLibrary/book (2).txt") == "new")
    }

    @Test func uploadSkipPolicyLeavesExistingFileUntouched() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        await server.addDirectory("/dav/LegadoLibrary/")
        await server.seed("/dav/LegadoLibrary/book.txt", contents: "old")
        let client = WebDAVLibraryClient(transport: server)
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("book.txt")
        try Data("new".utf8).write(to: local)

        let result = try await client.upload(fileURL: local, conflictPolicy: .skip, credentials: credentials)
        #expect(result == WebDAVLibraryUploadResult(fileName: "book.txt", originalFileName: "book.txt", skipped: true))
        #expect(await server.storedText("/dav/LegadoLibrary/book.txt") == "old")
        #expect(await server.recordedMethods().contains("PUT") == false)
    }

    @Test func uploadOverwritePolicyReplacesExistingFile() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        await server.addDirectory("/dav/LegadoLibrary/")
        await server.seed("/dav/LegadoLibrary/book.txt", contents: "old")
        let client = WebDAVLibraryClient(transport: server)
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("book.txt")
        try Data("new".utf8).write(to: local)

        let result = try await client.upload(fileURL: local, conflictPolicy: .overwrite, credentials: credentials)
        #expect(result.fileName == "book.txt")
        #expect(await server.storedText("/dav/LegadoLibrary/book.txt") == "new")
    }

    @Test func uploadRetriesWithRenamedFileWhenServerReportsConcurrentConflict() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        let client = WebDAVLibraryClient(transport: server)
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("book.txt")
        try Data("new".utf8).write(to: local)
        await server.setConflictNextPut()

        let result = try await client.upload(fileURL: local, conflictPolicy: .rename, credentials: credentials)
        #expect(result.fileName == "book (2).txt")
        #expect(await server.storedText("/dav/LegadoLibrary/book (2).txt") == "new")
    }

    @Test func uploadRejectsUnsupportedFormatBeforeContactingServer() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        let client = WebDAVLibraryClient(transport: server)
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("installer.exe")
        try Data("mz".utf8).write(to: local)

        await #expect(throws: WebDAVLibraryError.unsupportedFormat("installer.exe")) {
            _ = try await client.upload(fileURL: local, credentials: credentials)
        }
        #expect(await server.requests.isEmpty)
    }

    @Test func uploadSurfacesAuthenticationFailures() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        let client = WebDAVLibraryClient(transport: server)
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = dir.appendingPathComponent("book.txt")
        try Data("new".utf8).write(to: local)
        var wrong = credentials
        wrong.password = "wrong"

        await #expect(throws: WebDAVError.unauthorized) {
            _ = try await client.upload(fileURL: local, credentials: wrong)
        }
    }

    // MARK: - Download and delete

    @Test func downloadWritesRemoteFileAndReportsMissingFiles() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        await server.addDirectory("/dav/LegadoLibrary/")
        await server.seed("/dav/LegadoLibrary/三体.epub", contents: "epub-bytes")
        let client = WebDAVLibraryClient(transport: server)
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = dir.appendingPathComponent("download/三体.epub")

        let written = try await client.download(remoteFileName: "三体.epub", credentials: credentials, to: destination)
        #expect(written == destination)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "epub-bytes")

        await #expect(throws: WebDAVError.notFound("missing.epub")) {
            _ = try await client.download(
                remoteFileName: "missing.epub",
                credentials: credentials,
                to: dir.appendingPathComponent("missing.epub")
            )
        }
    }

    @Test func deleteRemovesRemoteFileAndIsIdempotent() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        await server.addDirectory("/dav/LegadoLibrary/")
        await server.seed("/dav/LegadoLibrary/book.txt", contents: "old")
        let client = WebDAVLibraryClient(transport: server)

        try await client.delete(remoteFileName: "book.txt", credentials: credentials)
        #expect(await server.files.isEmpty)
        try await client.delete(remoteFileName: "book.txt", credentials: credentials)
    }

    @Test func transportFailuresAreNormalizedToWebDAVResponses() async throws {
        let server = WebDAVLibraryMockServer(username: "reader", password: "secret")
        let client = WebDAVLibraryClient(transport: WebDAVLibraryThrowingTransport(server: server))
        #expect(try await client.list(credentials: credentials).isEmpty)
        var wrong = credentials
        wrong.password = "wrong"
        await #expect(throws: WebDAVError.unauthorized) {
            _ = try await client.list(credentials: wrong)
        }
    }

    @Test func invalidServerAddressIsRejected() async {
        let client = WebDAVLibraryClient(transport: WebDAVLibraryMockServer(username: "reader", password: "secret"))
        let bad = WebDAVCredentials(serverURL: "not a url", username: "reader", password: "secret")
        await #expect(throws: WebDAVError.self) {
            _ = try await client.list(credentials: bad)
        }
    }
}
