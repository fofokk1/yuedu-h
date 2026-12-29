import SwiftUI
import UniformTypeIdentifiers

struct WebDAVLibraryView: View {
    @StateObject private var model = WebDAVLibraryModel()
    @EnvironmentObject private var library: BookLibraryModel
    @State private var isImporting = false
    @State private var deletingEntry: WebDAVLibraryEntry?

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static var bookContentTypes: [UTType] {
        let epub = UTType(filenameExtension: "epub") ?? UTType(importedAs: "org.idpf.epub-container")
        let cbz = UTType(filenameExtension: "cbz") ?? UTType(importedAs: "com.macitbetter.cbz-archive")
        let mobi = UTType(filenameExtension: "mobi") ?? UTType(importedAs: "com.amazon.mobi")
        let azw = UTType(filenameExtension: "azw") ?? UTType(importedAs: "com.amazon.azw")
        let umd = UTType(filenameExtension: "umd") ?? UTType(importedAs: "com.yueduh.reader.umd")
        return [.plainText, epub, cbz, mobi, azw, umd, .zip, .pdf]
    }

    var body: some View {
        Form {
            connectionSection
            if model.isConfigured {
                actionSection
                librarySection
            } else {
                Section {
                    Text("填写 WebDAV 服务器地址、账号和密码后，即可浏览、上传和下载云端书籍。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            statusSection
        }
        .navigationTitle("WebDAV 书库")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(model.isWorking)
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: Self.bookContentTypes,
            allowsMultipleSelection: true
        ) { result in
            model.uploadPicked(result)
        }
        .confirmationDialog(
            "删除云端书籍？",
            isPresented: Binding(
                get: { deletingEntry != nil },
                set: { if !$0 { deletingEntry = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let target = deletingEntry {
                    deletingEntry = nil
                    Task { await model.delete(target) }
                }
            }
            Button("取消", role: .cancel) { deletingEntry = nil }
        } message: {
            Text("将从 WebDAV 服务器永久删除「\(deletingEntry?.fileName ?? "")」，不会影响本机书架。")
        }
        .task { await model.loadIfNeeded() }
        .onDisappear { model.persistConfiguration() }
    }

    private var connectionSection: some View {
        Section {
            TextField("服务器地址（如 https://dav.jianguoyun.com/dav/）", text: $model.settings.serverURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
            TextField("账号", text: $model.settings.username)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
            SecureField("密码或应用专用密码", text: $model.password)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
            Picker("同名文件处理", selection: $model.settings.conflictPolicy) {
                ForEach(WebDAVLibraryConflictPolicy.allCases, id: \.self) { policy in
                    Text(policy.title).tag(policy)
                }
            }
            ReadingLabeledContent("远端目录", value: WebDAVLibraryClient.remoteDirectoryName)
        } header: {
            Text("WebDAV 服务器")
        } footer: {
            Text("书籍保存在服务器的 \(WebDAVLibraryClient.remoteDirectoryName) 目录，与自动备份分开存放。支持坚果云、Nextcloud、Alist、群晖等标准 WebDAV 服务；账号和密码可与「自动备份」共用。")
        }
    }

    private var actionSection: some View {
        Section {
            Button("测试连接并刷新列表", systemImage: "arrow.clockwise") {
                Task { await model.testConnection() }
            }
            Button("上传书籍到云端…", systemImage: "square.and.arrow.up") {
                isImporting = true
            }
        } footer: {
            Text("上传只发送所选的书籍文件本身，不会上传书架记录、阅读进度或备份。")
        }
    }

    private var librarySection: some View {
        Section {
            if model.entries.isEmpty {
                Text(model.hasLoaded ? "云端书库为空。" : "点击「测试连接并刷新列表」读取云端书籍。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.entries) { entry in
                    entryRow(entry)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("删除", role: .destructive) { deletingEntry = entry }
                        }
                }
            }
        } header: {
            Text("云端书籍（\(model.entries.count)）")
        } footer: {
            if !model.entries.isEmpty {
                Text("点击「下载」将书籍下载到本机并导入书架，导入后可离线阅读。左滑可删除云端文件，不影响本机书架。")
            }
        }
    }

    private func entryRow(_ entry: WebDAVLibraryEntry) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "book.closed")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.fileName)
                    .lineLimit(2)
                Text(Self.detailText(for: entry))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("下载") {
                Task { await model.download(entry, into: library) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("下载 \(entry.fileName)")
        }
    }

    @ViewBuilder
    private var statusSection: some View {
        if model.isWorking {
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(model.workingLabel)
                        .foregroundStyle(.secondary)
                }
            }
        }
        if let status = model.statusMessage {
            Section {
                Label(
                    status,
                    systemImage: model.isStatusError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .foregroundStyle(model.isStatusError ? Color.red : Color.green)
            }
        }
    }

    private static func detailText(for entry: WebDAVLibraryEntry) -> String {
        var parts: [String] = []
        if entry.sizeBytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: entry.sizeBytes, countStyle: .file))
        }
        if let modified = entry.lastModified {
            parts.append(dateFormatter.string(from: modified))
        }
        return parts.isEmpty ? "云端书籍" : parts.joined(separator: " · ")
    }
}
