import Foundation
import SwiftUI

struct WebDAVLibrarySettings: Codable, Equatable {
    var serverURL: String = ""
    var username: String = ""
    var conflictPolicy: WebDAVLibraryConflictPolicy = .rename
}

private struct WebDAVLibraryImportError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Manages the WebDAV remote book library: connection settings, listing,
/// uploading local books, downloading books into the local shelf, and
/// deleting cloud files. Independent from the automatic backup coordinator,
/// but shares the same server/account fields and Keychain password when the
/// user has already configured WebDAV backups.
@MainActor
final class WebDAVLibraryModel: ObservableObject {
    private static let settingsKey = "webdavLibrarySettingsV1"
    private static let backupSettingsKey = "webdavBackupSettingsV1"

    @Published var settings: WebDAVLibrarySettings
    @Published var password: String
    @Published private(set) var entries: [WebDAVLibraryEntry] = []
    @Published private(set) var isWorking = false
    @Published private(set) var workingLabel = ""
    @Published private(set) var statusMessage: String?
    @Published private(set) var isStatusError = false
    @Published private(set) var hasLoaded = false

    private let client: WebDAVLibraryClient
    private var persistedPassword: String

    init(client: WebDAVLibraryClient = WebDAVLibraryClient()) {
        self.client = client
        var initial = WebDAVLibrarySettings()
        if let raw = UserDefaults.standard.data(forKey: Self.settingsKey),
           let decoded = try? JSONDecoder().decode(WebDAVLibrarySettings.self, from: raw) {
            initial = decoded
        } else if let raw = UserDefaults.standard.data(forKey: Self.backupSettingsKey),
                  let backup = try? JSONDecoder().decode(WebDAVBackupSettings.self, from: raw),
                  backup.provider == .webDAV {
            // First visit: reuse the server and account already configured for backups.
            initial.serverURL = backup.serverURL
            initial.username = backup.username
        }
        self.settings = initial
        let savedPassword = WebDAVKeychain.loadPassword()
        self.password = savedPassword
        self.persistedPassword = savedPassword
    }

    var credentials: WebDAVCredentials {
        WebDAVCredentials(
            serverURL: settings.serverURL,
            remoteDirectory: WebDAVLibraryClient.remoteDirectoryName,
            username: settings.username,
            password: password
        )
    }

    var isConfigured: Bool { credentials.isConfigured }

    @discardableResult
    func persistConfiguration() -> Bool {
        if password != persistedPassword {
            do {
                try WebDAVKeychain.savePassword(password)
                persistedPassword = password
            } catch {
                setError("无法保存 WebDAV 密码：\(error.localizedDescription)")
                return false
            }
        }
        if let encoded = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(encoded, forKey: Self.settingsKey)
        }
        return true
    }

    /// Loads the cloud listing the first time the page is shown.
    func loadIfNeeded() async {
        guard !hasLoaded, !isWorking, isConfigured else { return }
        await refresh()
    }

    func testConnection() async {
        guard begin("正在测试 WebDAV 连接…") else { return }
        defer { isWorking = false }
        do {
            try await client.testConnection(credentials: credentials)
            try await client.ensureDirectory(credentials: credentials)
            entries = try await client.list(credentials: credentials)
            hasLoaded = true
            setSuccess(entries.isEmpty ? "连接成功，云端书库为空" : "连接成功，云端书库共有 \(entries.count) 本书")
        } catch {
            setError(error.localizedDescription)
        }
    }

    func refresh() async {
        guard begin("正在读取云端书库…") else { return }
        defer { isWorking = false }
        do {
            entries = try await client.list(credentials: credentials)
            hasLoaded = true
            setSuccess(entries.isEmpty ? "云端书库为空" : "云端书库共有 \(entries.count) 本书")
        } catch {
            setError(error.localizedDescription)
        }
    }

    func uploadPicked(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            let files = urls.map(SecurityScopedImportURL.init)
            Task { await upload(files) }
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                setError(error.localizedDescription)
            }
        }
    }

    func upload(_ files: [SecurityScopedImportURL]) async {
        guard begin("正在上传到 WebDAV 书库…") else { return }
        defer { isWorking = false }

        var uploaded: [WebDAVLibraryUploadResult] = []
        var failures: [String] = []
        for file in files {
            let name = file.url.lastPathComponent
            workingLabel = "正在上传 \(name)…"
            do {
                let result = try await client.upload(
                    fileURL: file.url,
                    remoteFileName: name,
                    conflictPolicy: settings.conflictPolicy,
                    credentials: credentials
                )
                uploaded.append(result)
            } catch {
                failures.append("\(name)：\(error.localizedDescription)")
            }
        }
        // Keep the security-scoped grants alive until every PUT has finished.
        withExtendedLifetime(files) {}

        if let latest = try? await client.list(credentials: credentials) {
            entries = latest
            hasLoaded = true
        }

        let saved = uploaded.filter { !$0.skipped }
        let skipped = uploaded.filter(\.skipped)
        var parts: [String] = []
        if !saved.isEmpty {
            let renamed = saved.filter { $0.fileName != $0.originalFileName }
            var text = "已上传 \(saved.count) 本"
            if !renamed.isEmpty {
                text += "（已重命名：" + renamed.map { "「\($0.originalFileName)」→「\($0.fileName)」" }.joined(separator: "、") + "）"
            }
            parts.append(text)
        }
        if !skipped.isEmpty {
            parts.append("跳过 \(skipped.count) 本同名文件")
        }
        if !failures.isEmpty {
            parts.append("失败 \(failures.count) 本：\n" + failures.joined(separator: "\n"))
        }
        if failures.isEmpty {
            setSuccess(parts.isEmpty ? "没有选择文件" : parts.joined(separator: "；"))
        } else {
            setError(parts.joined(separator: "\n"))
        }
    }

    /// Downloads a cloud book into a temporary folder and imports it into the
    /// local shelf through the regular local-book pipeline.
    func download(_ entry: WebDAVLibraryEntry, into library: BookLibraryModel) async {
        guard begin("正在下载 \(entry.fileName)…") else { return }
        defer { isWorking = false }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("webdav-library-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let localURL = directory.appendingPathComponent(entry.fileName)
            _ = try await client.download(
                remoteFileName: entry.fileName,
                credentials: credentials,
                to: localURL
            )
            workingLabel = "正在导入 \(entry.fileName)…"
            await library.importLocalFiles([localURL])
            if let failure = library.errorMessage {
                library.clearError()
                throw WebDAVLibraryImportError(message: "导入书架失败：\(failure)")
            }
            setSuccess("已下载并导入书架：\(entry.fileName)")
        } catch {
            setError(error.localizedDescription)
        }
    }

    func delete(_ entry: WebDAVLibraryEntry) async {
        guard begin("正在删除 \(entry.fileName)…") else { return }
        defer { isWorking = false }
        do {
            try await client.delete(remoteFileName: entry.fileName, credentials: credentials)
            entries.removeAll { $0.fileName == entry.fileName }
            setSuccess("已从云端书库删除 \(entry.fileName)")
        } catch {
            setError(error.localizedDescription)
        }
    }

    private func begin(_ label: String) -> Bool {
        guard !isWorking else { return false }
        guard persistConfiguration() else { return false }
        guard isConfigured else {
            setError("请先填写 WebDAV 服务器地址、账号和密码")
            return false
        }
        isWorking = true
        workingLabel = label
        clearStatus()
        return true
    }

    private func clearStatus() {
        statusMessage = nil
        isStatusError = false
    }

    private func setSuccess(_ message: String) {
        statusMessage = message
        isStatusError = false
    }

    private func setError(_ message: String) {
        statusMessage = message
        isStatusError = true
    }
}
