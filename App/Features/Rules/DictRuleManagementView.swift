import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class DictRuleManagementModel: ObservableObject {
    @Published private(set) var rules: [DictRule] = []
    @Published var message: String?
    private let repository: SQLiteConfigurationRepository?
    private var saveTask: Task<Result<Void, Error>, Never>?
    private var saveGeneration = 0
    private var persistedRules: [DictRule] = []

    init() {
        repository = (try? LegadoDatabase.shared()).map {
            SQLiteConfigurationRepository(database: $0)
        }
    }

    func load() async {
        guard let repository else { message = "无法打开词典规则数据库"; return }
        _ = await saveTask?.value
        do {
            let loaded = try await repository.loadDictRules()
            rules = loaded
            persistedRules = loaded
        } catch {
            message = error.localizedDescription
        }
    }

    func save(originalName: String, _ rule: DictRule) async -> Bool {
        let value: DictRule
        do { value = try rule.validated() } catch { message = error.localizedDescription; return false }
        var updated = rules
        if let index = updated.firstIndex(where: { $0.name == originalName }) {
            updated[index] = value
        } else {
            var created = value
            if created.sortNumber == 0 {
                created.sortNumber = (updated.map(\.sortNumber).max() ?? 0) + 1
            }
            updated.append(created)
        }
        return await persist(updated)
    }

    func toggle(_ rule: DictRule) async {
        var value = rule
        value.enabled.toggle()
        _ = await save(originalName: rule.name, value)
    }

    func remove(at offsets: IndexSet) async {
        _ = await persist(rules.enumerated().filter { !offsets.contains($0.offset) }.map(\.element))
    }

    func move(from offsets: IndexSet, to destination: Int) async {
        var updated = rules
        updated.move(fromOffsets: offsets, toOffset: destination)
        for index in updated.indices { updated[index].sortNumber = index + 1 }
        _ = await persist(updated)
    }

    func importText(_ text: String) async -> String? {
        do {
            let imported = try await DictRuleImporter.importText(text)
            _ = try await merge(imported)
            return nil
        } catch { return error.localizedDescription }
    }

    func importData(_ data: Data) async {
        do {
            let count = try await merge(DictRuleImporter.decode(data))
            message = "已导入 \(count) 条词典规则"
        } catch { message = error.localizedDescription }
    }

    func importFile(_ file: SecurityScopedImportURL) async {
        guard !file.isDirectory else {
            message = "所选项目是文件夹，请选择词典规则 JSON 文件。"
            return
        }
        do {
            let data = try await Task.detached(priority: .userInitiated) { try file.readData() }.value
            await importData(data)
        } catch {
            message = "无法读取词典规则文件“\(file.url.lastPathComponent)”：\(error.localizedDescription)"
        }
    }

    private func merge(_ decoded: [DictRule]) async throws -> Int {
        guard !decoded.isEmpty else { throw DictionaryRuleError.invalidRule("词典规则内容为空") }
        var merged = rules
        var nextSort = (merged.map(\.sortNumber).max() ?? 0) + 1
        for value in decoded {
            if let index = merged.firstIndex(where: { $0.name == value.name }) {
                merged[index] = value
            } else {
                var created = value
                if created.sortNumber == 0 { created.sortNumber = nextSort; nextSort += 1 }
                merged.append(created)
            }
        }
        try await saveRules(merged)
        return decoded.count
    }

    private func saveRules(_ values: [DictRule]) async throws {
        guard let repository else { throw LegadoDatabaseError.open("无法打开词典规则数据库") }
        let sorted = try DictRule.validated(values)
        rules = sorted
        saveGeneration &+= 1
        let generation = saveGeneration
        let previousSave = saveTask
        let task = Task { @MainActor [weak self, repository] () -> Result<Void, Error> in
            _ = await previousSave?.value
            do {
                try await repository.saveDictRules(sorted)
                self?.persistedRules = sorted
                return .success(())
            } catch {
                if let self, saveGeneration == generation { rules = persistedRules }
                return .failure(error)
            }
        }
        saveTask = task
        let result = await task.value
        if saveGeneration == generation { saveTask = nil }
        try result.get()
    }

    private func persist(_ values: [DictRule]) async -> Bool {
        do {
            try await saveRules(values)
            return true
        } catch { message = error.localizedDescription; return false }
    }
}

struct DictRuleManagementView: View {
    @StateObject private var model = DictRuleManagementModel()
    @State private var editing: DictRule?
    @State private var importing = false
    @State private var showsTextImport = false
    @State private var exporting = false

    var body: some View {
        List {
            if model.rules.isEmpty {
                ReadingUnavailableView("没有词典规则", systemImage: "character.book.closed")
            }
            Section {
                ForEach(model.rules) { rule in
                    Button { editing = rule } label: {
                        HStack(spacing: 12) {
                            Image(systemName: rule.enabled ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(rule.enabled ? ReadingTheme.accent : .secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(rule.name).foregroundStyle(.primary)
                                Text(rule.urlRule).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                    .swipeActions(edge: .leading) {
                        Button(rule.enabled ? "停用" : "启用") { Task { await model.toggle(rule) } }
                            .tint(rule.enabled ? .orange : .green)
                    }
                }
                .onDelete { offsets in Task { await model.remove(at: offsets) } }
                .onMove { offsets, destination in Task { await model.move(from: offsets, to: destination) } }
            } footer: {
                Text("查词时按顺序使用已启用的规则；全部失败后会回退到系统词典。")
            }
        }
        .navigationTitle("词典规则")
        .toolbar {
            ToolbarItem(placement: .primaryAction) { EditButton() }
            ToolbarItem(placement: .primaryAction) {
                Button("新建", systemImage: "plus") { editing = DictRule() }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("粘贴 JSON、URL 或阅读口令", systemImage: "doc.on.clipboard") { showsTextImport = true }
                    Button("导入 JSON", systemImage: "square.and.arrow.down") { importing = true }
                    Button("导出 JSON", systemImage: "square.and.arrow.up") { exporting = true }
                        .disabled(model.rules.isEmpty)
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .task { await model.load() }
        .sheet(isPresented: $showsTextImport) {
            RuleTextImportSheet(title: "导入词典规则", submit: model.importText)
        }
        .sheet(item: $editing) { value in
            DictRuleEditView(value: value, originalName: value.name) { original, updated in
                await model.save(originalName: original, updated)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url):
                let file = SecurityScopedImportURL(url: url)
                Task { await model.importFile(file) }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    model.message = error.localizedDescription
                }
            }
        }
        .fileExporter(
            isPresented: $exporting,
            document: DictRuleDocument(rules: model.rules),
            contentType: .json,
            defaultFilename: "dictRules.json"
        ) { result in
            if case .failure(let error) = result { model.message = error.localizedDescription }
        }
        .alert("词典规则", isPresented: Binding(
            get: { model.message != nil },
            set: { if !$0 { model.message = nil } }
        )) { Button("好") { model.message = nil } } message: { Text(model.message ?? "") }
    }
}

private struct DictRuleEditView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var value: DictRule
    @State private var saving = false
    let originalName: String
    let save: (String, DictRule) async -> Bool

    init(value: DictRule, originalName: String, save: @escaping (String, DictRule) async -> Bool) {
        _value = State(initialValue: value)
        self.originalName = originalName
        self.save = save
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    TextField("名称", text: $value.name)
                }
                Section {
                    ReadingTextField("搜索地址（使用 {{key}} 表示查询词）", text: $value.urlRule, axis: .vertical)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                } header: {
                    Text("搜索地址")
                } footer: {
                    Text("支持 GET/POST、请求头与 JSON 参数等 Legado URL 规则写法。")
                }
                Section {
                    ReadingTextField("显示规则（留空时直接显示响应内容）", text: $value.showRule, axis: .vertical)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                } header: {
                    Text("显示规则")
                } footer: {
                    Text("支持 CSS、JSONPath、正则等 Legado 规则，用于从响应中提取释义。")
                }
                Section {
                    Toggle("启用", isOn: $value.enabled)
                    Stepper(value: $value.sortNumber, in: 0...100_000) {
                        Text("排序：\(value.sortNumber)")
                    }
                }
            }
            .navigationTitle(originalName.isEmpty ? "新建词典规则" : "编辑词典规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "保存中…" : "保存") {
                        saving = true
                        Task { if await save(originalName, value) { dismiss() }; saving = false }
                    }.disabled(saving)
                }
            }
        }
    }
}

private struct DictRuleDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let rules: [DictRule]
    init(rules: [DictRule]) { self.rules = rules }
    init(configuration: ReadConfiguration) throws { rules = [] }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return FileWrapper(regularFileWithContents: try encoder.encode(rules))
    }
}