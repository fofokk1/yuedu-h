import Foundation
import Testing
@testable import LegadoCore

private struct DictMockFailure: Error {}

private actor DictMockTransport: HTTPTransport {
    private var handlers: [@Sendable (URLRequest) throws -> HTTPResponse]
    private(set) var requests: [URLRequest] = []

    init(_ handlers: [@Sendable (URLRequest) throws -> HTTPResponse]) {
        self.handlers = handlers
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        guard !handlers.isEmpty else { throw DictMockFailure() }
        let handler = handlers.count == 1 ? handlers[0] : handlers.removeFirst()
        return try handler(request)
    }
}

struct DictionaryRuleTests {
    private func rule(
        _ name: String,
        url: String = "https://dict.test/search?q={{key}}",
        show: String = "",
        enabled: Bool = true,
        sort: Int = 0
    ) -> DictRule {
        DictRule(name: name, urlRule: url, showRule: show, enabled: enabled, sortNumber: sort)
    }

    // MARK: - Import

    @Test func decodesArraySingleObjectAndWrappedExports() throws {
        let array = #"[{"name":"汉典","urlRule":"https://a.test/?q={{key}}","showRule":"@CSS:.x@text","enable":false,"sortNumber":2}]"#
        let decoded = try DictRuleImporter.decode(Data(array.utf8))
        #expect(decoded == [DictRule(name: "汉典", urlRule: "https://a.test/?q={{key}}", showRule: "@CSS:.x@text", enabled: false, sortNumber: 2)])

        let single = #"{"name":"甲","urlRule":"https://a.test/{{key}}"}"#
        let one = try DictRuleImporter.decode(Data(single.utf8))
        #expect(one.map(\.name) == ["甲"])
        #expect(one[0].enabled)
        #expect(one[0].sortNumber == 0)

        let wrapped = #"{"dictRules":[{"name":"b","urlRule":"https://b.test","sortNumber":1},{"name":"a","urlRule":"https://a.test","sortNumber":1},{"name":"c","urlRule":"https://c.test","sortNumber":0}]}"#
        #expect(try DictRuleImporter.decode(Data(wrapped.utf8)).map(\.name) == ["c", "a", "b"])

        let items = #"{"items":[{"name":"条目","urlRule":"https://i.test"}]}"#
        #expect(try DictRuleImporter.decode(Data(items.utf8)).map(\.name) == ["条目"])

        let encoded = try JSONEncoder().encode(decoded)
        #expect(String(decoding: encoded, as: UTF8.self).contains("\"enabled\":false"))
        #expect(try JSONDecoder().decode([DictRule].self, from: encoded) == decoded)
    }

    @Test func decodesUTF16FilesAndRejectsMalformedInput() throws {
        let text = #"[{"name":"宽字符","urlRule":"https://u.test"}]"#
        var data = Data([0xFF, 0xFE])
        data.append(text.data(using: .utf16LittleEndian) ?? Data())
        #expect(try DictRuleImporter.decode(data).map(\.name) == ["宽字符"])

        #expect(throws: DictionaryRuleError.invalidRule("无法解析词典规则 JSON。")) {
            _ = try DictRuleImporter.decode(Data("{broken".utf8))
        }
        #expect(throws: DictionaryRuleError.invalidRule("词典规则内容为空")) {
            _ = try DictRuleImporter.decode(Data("[]".utf8))
        }
        #expect(throws: DictionaryRuleError.invalidRule("词典规则内容为空")) {
            _ = try DictRuleImporter.decode(Data("  \n ".utf8))
        }
        #expect(throws: DictionaryRuleError.invalidRule("词典规则名称不能为空")) {
            _ = try DictRuleImporter.decode(Data("{}".utf8))
        }
        #expect(throws: DictionaryRuleError.invalidRule("词条 甲 的搜索地址不能为空")) {
            _ = try DictRuleImporter.decode(Data(#"{"name":"甲"}"#.utf8))
        }
        #expect(throws: DictionaryRuleError.invalidRule("请选择包含词典规则的 JSON 文件。")) {
            _ = try DictRuleImporter.decode(Data("name,urlRule".utf8))
        }
        #expect(throws: DictionaryRuleError.invalidRule("词典规则名称重复：重复")) {
            _ = try DictRuleImporter.decode(Data(#"[{"name":"重复","urlRule":"https://a.test"},{"name":"重复","urlRule":"https://b.test"}]"#.utf8))
        }
        let tooMany = (0 ..< 2_001).map { #"{"name":"r\#($0)","urlRule":"https://a.test"}"# }.joined(separator: ",")
        #expect(throws: DictionaryRuleError.invalidRule("词典规则数量超过上限")) {
            _ = try DictRuleImporter.decode(Data("[\(tooMany)]".utf8))
        }
    }

    @Test func importTextAcceptsPastedJSONAndTypedShibbolethTokens() async throws {
        let json = #"[{"name":"粘贴","urlRule":"https://a.test/{{key}}"}]"#
        #expect(try await DictRuleImporter.importText(json).map(\.name) == ["粘贴"])

        let url = try #require(URL(string: "https://rules.test/dict.json"))
        let token = LegadoShibboleth.encode(url: url.absoluteString, kind: .dictRule)
        #expect(try RuleImportInput.parse("分享：\(token) 完", kind: "dictRule") == .remote(url, withoutUserAgent: false))
        #expect(throws: BookSourceImportError.self) {
            _ = try RuleImportInput.parse(token, kind: "bookSource")
        }
    }

    // MARK: - Lookup

    @Test func lookupEncodesTermAndRunsConfiguredRequest() async throws {
        #expect(DictionaryRuleService.percentEncoded("a&b c") == "a%26b%20c")
        #expect(DictionaryRuleService.percentEncoded("三体") == "%E4%B8%89%E4%BD%93")

        let transport = DictMockTransport([{ request in
            let url = try #require(request.url)
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "X-Test") == "yes")
            #expect(request.value(forHTTPHeaderField: "Accept") != nil)
            #expect(String(decoding: request.httpBody ?? Data(), as: UTF8.self) == "q=a%26b%20c")
            return HTTPResponse(data: Data("<p>释义正文</p>".utf8), statusCode: 200, headers: [:], finalURL: url)
        }])
        let service = DictionaryRuleService(transport: transport)
        let configured = rule("POST 词典", url: #"https://dict.test/lookup, {"method":"POST","headers":{"X-Test":"yes"},"body":"q={{key}}"}"#)
        let result = try await service.lookup(word: " a&b c ", in: [configured, rule("备用")])
        #expect(result.ruleName == "POST 词典")
        #expect(result.term == "a&b c")
        #expect(result.content == "<p>释义正文</p>")
        #expect(result.sourceURL?.absoluteString == "https://dict.test/lookup")
        let requests = await transport.requests
        #expect(requests.count == 1)
    }

    @Test func showRuleExtractsCSSAndJSONPathDefinitions() async throws {
        let cssTransport = DictMockTransport([{ request in
            let url = try #require(request.url)
            return HTTPResponse(
                data: Data("<html><body><div class=\"definition\"> 词义解释 </div></body></html>".utf8),
                statusCode: 200, headers: [:], finalURL: url
            )
        }])
        let cssResult = try await DictionaryRuleService(transport: cssTransport)
            .lookup(word: "词", in: [rule("CSS 词典", show: "@CSS:.definition@text")])
        #expect(cssResult.content == "词义解释")

        let jsonTransport = DictMockTransport([{ request in
            let url = try #require(request.url)
            return HTTPResponse(data: Data(#"{"definition":"来自 JSON 的释义"}"#.utf8), statusCode: 200, headers: [:], finalURL: url)
        }])
        let jsonResult = try await DictionaryRuleService(transport: jsonTransport)
            .lookup(word: "词", in: [rule("JSON 词典", show: "$.definition")])
        #expect(jsonResult.content == "来自 JSON 的释义")
    }

    @Test func lookupFallsBackToNextEnabledRule() async throws {
        let transport = DictMockTransport([
            { _ in throw DictMockFailure() },
            { request in
                let url = try #require(request.url)
                return HTTPResponse(data: Data(), statusCode: 503, headers: [:], finalURL: url)
            },
            { request in
                let url = try #require(request.url)
                return HTTPResponse(data: Data("有释义".utf8), statusCode: 200, headers: [:], finalURL: url)
            }
        ])
        let service = DictionaryRuleService(transport: transport)
        let result = try await service.lookup(word: "词", in: [
            rule("一", url: "https://one.test/{{key}}", sort: 1),
            rule("二", url: "https://two.test/{{key}}", sort: 2),
            rule("停用", url: "https://off.test/{{key}}", enabled: false, sort: 0),
            rule("三", url: "https://three.test/{{key}}", sort: 3)
        ])
        #expect(result.ruleName == "三")
        #expect(result.content == "有释义")
        let captured = await transport.requests
        #expect(captured.map { $0.url?.host } == ["one.test", "two.test", "three.test"])
    }

    @Test func lookupThrowsLastFailureAndValidatesInput() async {
        let transport = DictMockTransport([
            { _ in throw DictMockFailure() },
            { request in
                let url = try #require(request.url)
                return HTTPResponse(data: Data(), statusCode: 404, headers: [:], finalURL: url)
            }
        ])
        let service = DictionaryRuleService(transport: transport)
        await #expect(throws: DictionaryRuleError.httpStatus(404)) {
            _ = try await service.lookup(word: "词", in: [rule("一", sort: 1), rule("二", sort: 2)])
        }
        await #expect(throws: DictionaryRuleError.invalidTerm) {
            _ = try await service.lookup(word: "  \n ", in: [rule("一")])
        }
        await #expect(throws: DictionaryRuleError.noEnabledRule) {
            _ = try await service.lookup(word: "词", in: [rule("停用", enabled: false), rule("空地址", url: "  ")])
        }
        await #expect(throws: DictionaryRuleError.noEnabledRule) {
            _ = try await service.lookup(word: "词", in: [])
        }
    }

    @Test func lookupRejectsOversizedAndEmptyResponses() async {
        let oversized = DictMockTransport([{ request in
            let url = try #require(request.url)
            return HTTPResponse(
                data: Data(count: DictionaryRuleService.maximumResponseBytes + 1),
                statusCode: 200, headers: [:], finalURL: url
            )
        }])
        await #expect(throws: DictionaryRuleError.responseTooLarge) {
            _ = try await DictionaryRuleService(transport: oversized).lookup(word: "词", in: [self.rule("超大")])
        }
        let empty = DictMockTransport([{ request in
            let url = try #require(request.url)
            return HTTPResponse(data: Data("   ".utf8), statusCode: 200, headers: [:], finalURL: url)
        }])
        await #expect(throws: DictionaryRuleError.emptyResult("空白")) {
            _ = try await DictionaryRuleService(transport: empty).lookup(word: "词", in: [self.rule("空白")])
        }
    }

    @Test func cancelledLookupStopsPromptly() async {
        let transport = DictMockTransport([{ _ in throw CancellationError() }])
        let service = DictionaryRuleService(transport: transport)
        let task = Task { try await service.lookup(word: "词", in: [self.rule("一")]) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    // MARK: - Persistence

    @Test func databaseAndRepositoryRoundTripDictionaryRules() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appending(path: "legado.sqlite3"))
        let repository = SQLiteConfigurationRepository(database: database)

        let rules = [
            rule("后", url: "https://b.test/{{key}}", sort: 2),
            rule("前", url: "https://a.test/{{key}}", show: "@CSS:.x@text", enabled: false, sort: 1)
        ]
        try await repository.saveDictRules(rules)
        let loaded = try await repository.loadDictRules()
        #expect(loaded.map(\.name) == ["前", "后"])
        #expect(loaded.first?.showRule == "@CSS:.x@text")
        #expect(loaded.first?.enabled == false)

        try await database.replaceDictRules([rule("唯一", url: "https://c.test", sort: 5)])
        let single = try await database.loadDictRules()
        #expect(single.map(\.name) == ["唯一"])
        try await database.replaceDictRules([])
        let cleared = try await database.loadDictRules()
        #expect(cleared.isEmpty)
    }

    @Test func librarySnapshotCarriesDictionaryRulesAndMergesByName() throws {
        // Backups written before dictionary rules existed omit the `dictRules` key.
        var legacyJSON = try JSONSerialization.jsonObject(with: LibrarySnapshot.encode(LibrarySnapshot())) as? [String: Any]
        legacyJSON?.removeValue(forKey: "dictRules")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON ?? [:])
        let empty = try JSONDecoder().decode(LibrarySnapshot.self, from: legacyData)
        #expect(empty.dictRules.isEmpty)

        var local = LibrarySnapshot()
        local.dictRules = [rule("本地", url: "https://local.test", sort: 1)]
        var incoming = LibrarySnapshot()
        incoming.dictRules = [
            rule("本地", url: "https://remote.test", sort: 9),
            rule("新增", url: "https://new.test/{{key}}", sort: 2)
        ]
        let merged = local.merging(incoming)
        #expect(merged.dictRules.map(\.name) == ["本地", "新增"])
        #expect(merged.dictRules.first?.urlRule == "https://local.test")

        let roundTrip = try JSONDecoder().decode(LibrarySnapshot.self, from: LibrarySnapshot.encode(merged))
        #expect(roundTrip.dictRules == merged.dictRules)
        #expect(try merged.validated().dictRules.count == 2)

        var invalid = LibrarySnapshot()
        invalid.dictRules = [rule("重复", url: "https://a.test"), rule("重复", url: "https://b.test")]
        #expect(throws: LibraryBackupError.invalid("存在重复记录")) { _ = try invalid.validated() }
    }
}
