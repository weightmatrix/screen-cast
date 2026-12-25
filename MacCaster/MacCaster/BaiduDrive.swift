import AppKit
import AuthenticationServices
import Combine
import CryptoKit
import Security
import SwiftUI

private enum DriveError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

enum BaiduTransport {
    static let recordingsFolder = "投屏录课"
    static let defaultDestination = "/" + recordingsFolder

    struct UploadSnapshot: Equatable, Sendable {
        enum Phase: String, Equatable, Sendable {
            case hashing = "校验分片"
            case precreating = "准备上传"
            case uploading = "上传中"
            case merging = "合并校验"
            case rapid = "秒传完成"
            case completed = "已完成"
        }
        var phase: Phase
        var sentBytes: Int64
        var totalBytes: Int64
        var currentSlice: Int
        var totalSlices: Int
        var bytesPerSecond: Double

        var fraction: Double {
            guard totalBytes > 0 else { return phase == .completed || phase == .rapid ? 1 : 0 }
            if phase == .completed || phase == .rapid { return 1 }
            return min(1, max(0, Double(sentBytes) / Double(totalBytes)))
        }
    }

    static func recordingDirectory(for destination: String) -> String {
        destination == "/" ? defaultDestination : destination
    }

    static var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60; config.timeoutIntervalForResource = 900
        config.waitsForConnectivity = true
        config.httpCookieStorage = nil; config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let onSend: @Sendable (Int64) -> Void
        init(onSend: @escaping @Sendable (Int64) -> Void) { self.onSend = onSend }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            onSend(totalBytesSent)
        }
    }

    static func form(_ values: [String: String]) -> Data {
        var parts = URLComponents(); parts.queryItems = values.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        // application/x-www-form-urlencoded: a literal plus must remain encoded.
        return Data((parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
    }
    static func request(_ url: URL, form values: [String: String]? = nil, json: [String: Any]? = nil, multipart: Data? = nil, boundary: String = "", onSend: (@Sendable (Int64) -> Void)? = nil) async throws -> [String: Any] {
        try Task.checkCancellation()
        var request = URLRequest(url: url); request.cachePolicy = .reloadIgnoringLocalCacheData
        if let values { request.httpMethod = "POST"; request.httpBody = form(values); request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type") }
        if let json { request.httpMethod = "POST"; request.httpBody = try JSONSerialization.data(withJSONObject: json); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let multipart { request.httpMethod = "POST"; request.httpBody = multipart; request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type") }
        let data: Data; let response: URLResponse
        do {
            if let onSend {
                let delegate = UploadProgressDelegate(onSend: onSend)
                (data, response) = try await session.data(for: request, delegate: delegate)
            } else {
                (data, response) = try await session.data(for: request)
            }
        }
        catch { if Task.isCancelled { throw CancellationError() }; throw DriveError.message("网络请求失败，请检查连接后重试") }
        guard data.count <= 4 * 1024 * 1024, let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw DriveError.message("百度网盘服务暂不可用，请稍后重试") }
        if let code = result["errno"] as? Int, code != 0 { throw DriveError.message("百度网盘请求失败（\(code)），本地文件已保留") }
        if result["error"] != nil { throw DriveError.message("授权未完成或已失效，请重新登录百度网盘") }
        return result
    }
    static func url(_ path: String, token: String, parameters: [String: String] = [:], upload: Bool = false) -> URL {
        var url = URLComponents(string: (upload ? "https://d.pcs.baidu.com" : "https://pan.baidu.com") + path)!
        var parameters = parameters; parameters["access_token"] = token
        url.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B"); return url.url!
    }
    static func user(_ token: String) async throws -> (String, String) {
        let info = try await request(url("/rest/2.0/xpan/nas", token: token, parameters: ["method": "uinfo"]))
        guard let number = info["uk"] as? NSNumber else { throw DriveError.message("无法确认百度网盘账户，请重新授权") }
        return (number.stringValue, info["netdisk_name"] as? String ?? info["baidu_name"] as? String ?? "百度网盘用户")
    }
    static func hashes(_ file: URL, onProgress: (@Sendable (Int64, Int64) -> Void)? = nil) throws -> (Int64, [String]) {
        let total = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
        var size: Int64 = 0, list: [String] = []
        while let part = try handle.read(upToCount: 4 * 1024 * 1024), !part.isEmpty {
            try Task.checkCancellation()
            size += Int64(part.count)
            guard size <= 4 * 1024 * 1024 * 1024 else { throw DriveError.message("当前上传最多支持4GB单文件，本地录课已保留") }
            list.append(Insecure.MD5.hash(data: part).map { String(format: "%02x", $0) }.joined())
            onProgress?(size, max(total, size))
        }
        guard size > 0 else { throw DriveError.message("录课文件为空") }; return (size, list)
    }
    static func ensureLessonDirectory(parent: String, name: String, token: String) async throws -> String {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != ".", name != "..", name.utf8.count <= 240 else {
            throw DriveError.message("课程文件夹名字无效，本地录课已保留")
        }
        let path = (parent == "/" ? "" : parent) + "/" + name
        do {
            let result = try await request(url("/rest/2.0/xpan/file", token: token, parameters: ["method": "create"]),
                form: ["path": path, "isdir": "1", "size": "0", "block_list": "[]", "rtype": "0"])
            guard result["path"] as? String == path, result["isdir"] as? Int == 1 else {
                throw DriveError.message("网盘课程文件夹未能确认，本地录课已保留")
            }
        } catch {
            try Task.checkCancellation()
            // A previous part/retry may already have created it. Listing this exact
            // directory confirms it exists without accepting a same-name file.
            let result = try await request(url("/rest/2.0/xpan/file", token: token,
                parameters: ["method": "list", "dir": path, "start": "0", "limit": "1"]))
            guard result["list"] is [[String: Any]] else { throw DriveError.message("网盘课程文件夹不可用，本地录课已保留") }
        }
        return path
    }
    struct LocalFileStamp: Equatable {
        let size: Int64
        let modified: Date
        let inode: UInt64
    }
    static func localStamp(_ file: URL) throws -> LocalFileStamp {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, let date = attributes[.modificationDate] as? Date,
              let inode = attributes[.systemFileNumber] as? NSNumber else { throw DriveError.message("本地录课文件不可用") }
        return LocalFileStamp(size: size.int64Value, modified: date, inode: inode.uint64Value)
    }
    static func removeUploadedFile(_ file: URL, matching stamp: LocalFileStamp) throws {
        guard try localStamp(file) == stamp else { throw DriveError.message("本地文件上传后发生变化，已保留") }
        try FileManager.default.removeItem(at: file)
    }
    static func isConfirmedRemotePath(_ returned: String?, in directory: String) -> Bool {
        guard let returned else { return false }
        let prefix = (directory == "/" ? "" : directory) + "/"
        guard returned.hasPrefix(prefix) else { return false }
        let name = String(returned.dropFirst(prefix.count))
        return !name.isEmpty && !name.contains("/")
    }
    static func upload(_ file: URL, directory: String, token: String, tokenProvider: (@Sendable () async throws -> String)? = nil, onProgress: (@Sendable (UploadSnapshot) -> Void)? = nil) async throws {
        let sliceLimit: Int64 = 4 * 1024 * 1024
        let initialSize = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        onProgress?(UploadSnapshot(phase: .hashing, sentBytes: 0, totalBytes: initialSize, currentSlice: 0, totalSlices: 0, bytesPerSecond: 0))
        let (size, hashes) = try await Task.detached(priority: .utility) {
            try self.hashes(file) { readBytes, totalBytes in
                onProgress?(UploadSnapshot(phase: .hashing, sentBytes: readBytes, totalBytes: totalBytes, currentSlice: 0, totalSlices: 0, bytesPerSecond: 0))
            }
        }.value
        let totalSlices = hashes.count
        onProgress?(UploadSnapshot(phase: .precreating, sentBytes: 0, totalBytes: size, currentSlice: 0, totalSlices: totalSlices, bytesPerSecond: 0))
        let remote = (directory == "/" ? "" : directory) + "/" + file.lastPathComponent
        let blockList = String(data: try JSONSerialization.data(withJSONObject: hashes), encoding: .utf8)!
        var values = ["path": remote, "size": String(size), "isdir": "0", "block_list": blockList, "rtype": "1", "autoinit": "1"]
        var activeToken = try await (tokenProvider?() ?? token)
        let pre = try await request(url("/rest/2.0/xpan/file", token: activeToken, parameters: ["method": "precreate"]), form: values)
        if pre["return_type"] as? Int == 2 {
            guard pre["size"] as? Int64 == size, isConfirmedRemotePath(pre["path"] as? String, in: directory) else {
                throw DriveError.message("网盘秒传结果未能确认文件大小和路径，本地录课已保留")
            }
            onProgress?(UploadSnapshot(phase: .rapid, sentBytes: size, totalBytes: size, currentSlice: totalSlices, totalSlices: totalSlices, bytesPerSecond: 0))
            return
        }
        guard let uploadID = pre["uploadid"] as? String, !uploadID.isEmpty,
              let missing = pre["block_list"] as? [Int], missing.allSatisfy({ hashes.indices.contains($0) }) else { throw DriveError.message("百度预上传响应无效，本地文件已保留") }
        let missingSet = Set(missing)
        func sliceBytes(at index: Int) -> Int64 {
            let start = Int64(index) * sliceLimit
            return max(0, min(sliceLimit, size - start))
        }
        var confirmedBytes: Int64 = hashes.indices.filter { !missingSet.contains($0) }.reduce(Int64(0)) { $0 + sliceBytes(at: $1) }
        var completedSlices = totalSlices - missing.count
        let uploadStarted = ProcessInfo.processInfo.systemUptime
        var networkSentBase: Int64 = 0
        onProgress?(UploadSnapshot(phase: .uploading, sentBytes: confirmedBytes, totalBytes: size, currentSlice: completedSlices, totalSlices: totalSlices, bytesPerSecond: 0))

        let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
        for index in missing {
            try Task.checkCancellation(); try handle.seek(toOffset: UInt64(index) * UInt64(sliceLimit))
            guard let bytes = try handle.read(upToCount: Int(sliceLimit)), !bytes.isEmpty,
                  Insecure.MD5.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == hashes[index] else { throw DriveError.message("录课文件发生变化，已暂停上传") }
            let partLength = Int64(bytes.count)
            let baseConfirmed = confirmedBytes
            let baseNetwork = networkSentBase
            let sliceNumber = min(totalSlices, completedSlices + 1)

            // Retry an individual 4 MiB slice up to 3 times on transient network failures so large files don't restart from slice 0.
            var sliceAttempt = 0
            while true {
                try Task.checkCancellation()
                do {
                    activeToken = try await (tokenProvider?() ?? activeToken)
                    let boundary = "Touping-" + UUID().uuidString
                    var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"part\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
                    body.append(bytes); body.append(Data("\r\n--\(boundary)--\r\n".utf8))
                    let part = try await request(
                        url("/rest/2.0/pcs/superfile2", token: activeToken, parameters: ["method": "upload", "type": "tmpfile", "path": remote, "uploadid": uploadID, "partseq": String(index)], upload: true),
                        multipart: body,
                        boundary: boundary,
                        onSend: { sentInTask in
                            let clamped = min(partLength, max(0, sentInTask))
                            let elapsed = max(0.15, ProcessInfo.processInfo.systemUptime - uploadStarted)
                            let speed = Double(baseNetwork + clamped) / elapsed
                            onProgress?(UploadSnapshot(phase: .uploading, sentBytes: min(size, baseConfirmed + clamped), totalBytes: size, currentSlice: sliceNumber, totalSlices: totalSlices, bytesPerSecond: speed))
                        }
                    )
                    guard part["md5"] as? String == hashes[index] else { throw DriveError.message("百度分片校验未通过，本地文件已保留") }
                    break
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    sliceAttempt += 1
                    if sliceAttempt >= 3 { throw error }
                    try await Task.sleep(nanoseconds: UInt64(sliceAttempt * 2) * 1_000_000_000)
                }
            }
            confirmedBytes = min(size, baseConfirmed + partLength)
            networkSentBase = baseNetwork + partLength
            completedSlices = sliceNumber
            let elapsed = max(0.15, ProcessInfo.processInfo.systemUptime - uploadStarted)
            onProgress?(UploadSnapshot(phase: .uploading, sentBytes: confirmedBytes, totalBytes: size, currentSlice: completedSlices, totalSlices: totalSlices, bytesPerSecond: Double(networkSentBase) / elapsed))
        }
        onProgress?(UploadSnapshot(phase: .merging, sentBytes: size, totalBytes: size, currentSlice: totalSlices, totalSlices: totalSlices, bytesPerSecond: 0))
        activeToken = try await (tokenProvider?() ?? activeToken)
        values["uploadid"] = uploadID; values.removeValue(forKey: "autoinit")
        let result = try await request(url("/rest/2.0/xpan/file", token: activeToken, parameters: ["method": "create"]), form: values)
        guard result["size"] as? Int64 == size, isConfirmedRemotePath(result["path"] as? String, in: directory) else { throw DriveError.message("网盘文件校验未通过，请保留本地录课并检查网盘") }
        onProgress?(UploadSnapshot(phase: .completed, sentBytes: size, totalBytes: size, currentSlice: totalSlices, totalSlices: totalSlices, bytesPerSecond: 0))
    }
}

@MainActor final class BaiduDrive: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = BaiduDrive()
    static let callback = "https://zhibenwang.com/touping/baidu/callback"

    struct QueueItem: Identifiable, Equatable {
        var id: String { account + "|" + file }
        let file: String
        let account: String
        let remoteDirectory: String
        let attempts: Int
        let lastError: String?
        let fileExists: Bool
        let fileSize: Int64
        let isUploading: Bool
        let snapshot: BaiduTransport.UploadSnapshot?
    }

    struct CompletedItem: Identifiable, Equatable {
        let id = UUID()
        let file: String
        let remoteDirectory: String
        let fileSize: Int64
        let finishedAt: Date
        let localDeleted: Bool
    }

    @Published var enabled = UserDefaults.standard.bool(forKey: "lesson.baiduEnabled") {
        didSet { UserDefaults.standard.set(enabled, forKey: "lesson.baiduEnabled"); if enabled { startUploads() } else { cancelUploads() }; refreshQueueItems() }
    }
    @Published private(set) var status = "未登录百度网盘"
    @Published private(set) var accountName = ""
    @Published private(set) var pendingCount = 0
    @Published private(set) var isUploading = false
    @Published private(set) var activeFile: String?
    @Published private(set) var activeSnapshot: BaiduTransport.UploadSnapshot?
    @Published private(set) var queueItems: [QueueItem] = []
    @Published private(set) var recentCompleted: [CompletedItem] = []
    @Published private(set) var authenticating = false
    @Published private(set) var directories: [(path: String, name: String)] = []
    @Published var browserPath = "/"
    @Published var destination = BaiduTransport.recordingDirectory(for: UserDefaults.standard.string(forKey: "lesson.baiduDirectory") ?? "/") {
        didSet { UserDefaults.standard.set(destination, forKey: "lesson.baiduDirectory") }
    }
    private struct Credentials: Codable { var access: String; var refresh: String; var expires: Date; var account: String; var name: String }
    private struct Job: Codable { var file: String; var account: String; var directory: String; var attempts = 0; var lesson: String? = nil; var lastError: String? = nil }
    private var credentials: Credentials?
    private var jobs: [Job] = []
    private var webSession: ASWebAuthenticationSession?
    private var worker: Task<Void, Never>?
    private var workerID = UUID()
    private var uploadActivity: NSObjectProtocol?
    private var lastUIProgressAt: TimeInterval = 0
    private var authID = UUID()
    private var refreshWork: Task<String, Error>?
    private var folderSink: AnyCancellable?
    private let keyQuery: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Han.touping.baidu.oauth", kSecAttrAccount as String: "user", kSecUseDataProtectionKeychain as String: true]
    var loggedIn: Bool { credentials != nil }
    var pausedCount: Int { queueItems.filter { !$0.isUploading && (!$0.fileExists || $0.attempts >= 3) }.count }
    var missingFileCount: Int { queueItems.filter { !$0.fileExists }.count }
    override init() {
        super.init()
        var query = keyQuery; query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var stored: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &stored) == errSecSuccess, let data = stored as? Data, let saved = try? JSONDecoder().decode(Credentials.self, from: data) {
            credentials = saved; accountName = saved.name; status = "已保存百度网盘授权"
        }
        folderSink = RecordingFolderPreferences.shared.$folder.receive(on: DispatchQueue.main).sink { [weak self] _ in
            Task { @MainActor in self?.cancelUploads(); self?.loadQueue(); self?.startUploads() }
        }
    }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { NSApp.keyWindow ?? NSApp.windows.first ?? NSWindow() }
    private func broker(_ action: String, _ payload: [String: Any]) async throws -> [String: Any] {
        try await BaiduTransport.request(URL(string: "https://zhibenwang.com/touping/baidu/" + action)!, json: payload)
    }
    private func save(_ value: Credentials) throws {
        let data = try JSONEncoder().encode(value)
        let update = SecItemUpdate(keyQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecItemNotFound {
            var item = keyQuery; item[kSecValueData as String] = data; item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw DriveError.message("无法安全保存授权，请重试") }
        } else if update != errSecSuccess { throw DriveError.message("无法更新安全授权，请重试") }
        credentials = value; accountName = value.name
    }
    private func token() async throws -> String {
        guard let value = credentials else { throw DriveError.message("请先登录百度网盘") }
        if value.expires.timeIntervalSinceNow > 300 { return value.access }
        if let refreshWork { return try await refreshWork.value }
        let epoch = authID
        let work = Task { () throws -> String in
            let response = try await broker("refresh", ["refresh_token": value.refresh])
            guard authID == epoch else { throw CancellationError() }
            guard let access = response["access_token"] as? String else { throw DriveError.message("授权已失效，请重新登录百度网盘") }
            try save(Credentials(access: access, refresh: response["refresh_token"] as? String ?? value.refresh,
                expires: Date().addingTimeInterval(response["expires_in"] as? Double ?? 3600), account: value.account, name: value.name))
            return access
        }
        refreshWork = work
        defer { if authID == epoch { refreshWork = nil } }
        return try await work.value
    }

    func login(qr: Bool) {
        guard !authenticating else { return }; cancelUploads(); authenticating = true
        authID = UUID(); refreshWork?.cancel(); refreshWork = nil; let epoch = authID
        Task {
            defer { authenticating = false; startUploads() }
            do {
                let flow = try await broker("start", ["qr": qr])
                guard let state = flow["state"] as? String, let claim = flow["claim"] as? String,
                      let text = flow["authorize_url"] as? String, let url = URL(string: text), url.scheme == "https", url.host == "openapi.baidu.com" else { throw DriveError.message("百度授权入口无效") }
                let returned: URL = try await withCheckedThrowingContinuation { continuation in
                    webSession = ASWebAuthenticationSession(url: url, callbackURLScheme: "touping-baidu") { url, error in
                        if let url { continuation.resume(returning: url) } else { continuation.resume(throwing: DriveError.message("百度网盘登录已取消")) }
                    }
                    webSession?.presentationContextProvider = self; webSession?.prefersEphemeralWebBrowserSession = false
                    if webSession?.start() != true { continuation.resume(throwing: DriveError.message("无法打开百度授权窗口")); webSession = nil }
                }
                webSession = nil
                guard returned.scheme == "touping-baidu", returned.host == "oauth", URLComponents(url: returned, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "state" })?.value == state else { throw DriveError.message("授权校验失败，请重试") }
                let response = try await broker("complete", ["state": state, "claim": claim])
                guard let access = response["access_token"] as? String, let refresh = response["refresh_token"] as? String else { throw DriveError.message("百度未返回完整授权，请重新登录") }
                let (account, name) = try await BaiduTransport.user(access)
                guard authID == epoch else { throw CancellationError() }
                if credentials?.account != account { enabled = false; destination = BaiduTransport.defaultDestination }
                try save(Credentials(access: access, refresh: refresh, expires: Date().addingTimeInterval(response["expires_in"] as? Double ?? 3600), account: account, name: name))
                status = "已登录：" + name; startUploads()
            } catch { status = error.localizedDescription }
        }
    }
    func logout() { enabled = false; authID = UUID(); refreshWork?.cancel(); refreshWork = nil; cancelUploads(); webSession?.cancel(); webSession = nil; SecItemDelete(keyQuery as CFDictionary); credentials = nil; accountName = ""; status = "已退出百度网盘，待传录课仍保留在本机" }
    @Published private(set) var loadingDirectory = false
    @Published private(set) var directoryError: String?
    private var browseID = UUID()

    func browse(_ path: String) {
        let epoch = authID, id = UUID()
        browseID = id
        browserPath = path
        directories = []
        directoryError = nil
        loadingDirectory = true
        Task {
            defer { if browseID == id { loadingDirectory = false } }
            do {
                let access = try await token()
                let result = try await BaiduTransport.request(BaiduTransport.url("/rest/2.0/xpan/file", token: access, parameters: ["method": "list", "dir": path, "folder": "1", "order": "name", "start": "0", "limit": "1000"]))
                guard authID == epoch, browseID == id else { return }
                guard let entries = result["list"] as? [[String: Any]] else {
                    throw DriveError.message("百度网盘未返回目录列表")
                }
                directories = entries.compactMap { entry in
                    guard entry["isdir"] as? Int == 1, let child = entry["path"] as? String else { return nil }
                    let name = (child as NSString).lastPathComponent
                    guard !name.isEmpty, name != ".", name != "..",
                          child == (path == "/" ? "" : path) + "/" + name else { return nil }
                    return (child, name)
                }
            } catch {
                guard authID == epoch, browseID == id else { return }
                directoryError = error.localizedDescription
            }
        }
    }
    func createDirectory(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != ".", name != "..", name.count <= 80 else { status = "请填写有效的新目录名字"; return }
        let parent = browserPath, epoch = authID, id = UUID()
        browseID = id
        directoryError = nil
        loadingDirectory = true
        Task {
            defer { if browseID == id { loadingDirectory = false } }
            do {
                let access = try await token()
                let path = try await BaiduTransport.ensureLessonDirectory(parent: parent, name: name, token: access)
                guard authID == epoch, browseID == id else { return }
                browse(path)
            } catch {
                guard authID == epoch, browseID == id else { return }
                directoryError = error.localizedDescription
            }
        }
    }
    private var queueURL: URL? { RecordingFolderPreferences.shared.folder?.appendingPathComponent("tmp", isDirectory: true).appendingPathComponent("baidu-uploads.json") }

    private static func remoteDisplayPath(for job: Job) -> String {
        let base = BaiduTransport.recordingDirectory(for: job.directory)
        if let lesson = job.lesson, !lesson.isEmpty {
            return (base == "/" ? "" : base) + "/" + lesson
        }
        return base
    }

    func refreshQueueItems() {
        let root = RecordingFolderPreferences.shared.folder
        pendingCount = jobs.count
        queueItems = jobs.map { job in
            var exists = false
            var size: Int64 = 0
            if let fileURL = root?.appendingPathComponent(job.file),
               let values = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]),
               values.isSymbolicLink != true, values.isRegularFile == true {
                exists = true
                size = Int64(values.fileSize ?? 0)
            }
            let uploadingThis = isUploading && activeFile == job.file
            return QueueItem(
                file: job.file,
                account: job.account,
                remoteDirectory: Self.remoteDisplayPath(for: job),
                attempts: job.attempts,
                lastError: job.lastError,
                fileExists: exists,
                fileSize: uploadingThis ? max(size, activeSnapshot?.totalBytes ?? 0) : size,
                isUploading: uploadingThis,
                snapshot: uploadingThis ? activeSnapshot : nil
            )
        }
    }

    private func loadQueue() {
        guard let root = RecordingFolderPreferences.shared.folder, let url = queueURL else {
            jobs = []; refreshQueueItems(); return
        }
        do {
            _ = try RecordingFolderPreferences.cacheDirectory(in: root)
            if FileManager.default.fileExists(atPath: url.path) {
                let info = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey])
                guard info.isSymbolicLink != true, (info.fileSize ?? 0) <= 262144 else { throw DriveError.message("待传记录无效") }
                let data = try Data(contentsOf: url); guard data.count <= 262144 else { throw DriveError.message("待传记录过大，请保留本地文件并联系支持") }
                let loaded = try JSONDecoder().decode([Job].self, from: data)
                guard loaded.count <= 64, loaded.allSatisfy({ !$0.file.contains("/") && !$0.file.contains("\\") && $0.file.hasSuffix(".mp4") && $0.directory.hasPrefix("/") && $0.directory.utf8.count <= 2048 && $0.file.utf8.count <= 240 && (0...3).contains($0.attempts) }) else { throw DriveError.message("待传记录无效，本地文件已保留") }
                jobs = loaded
            } else { jobs = [] }
            refreshQueueItems()
        } catch { status = "无法读取待传记录，本地文件已保留"; refreshQueueItems() }
    }
    private func persistQueue() throws {
        guard let root = RecordingFolderPreferences.shared.folder, let url = queueURL else { throw DriveError.message("请先选择本地录课缓存目录") }
        _ = try RecordingFolderPreferences.cacheDirectory(in: root)
        try JSONEncoder().encode(jobs).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        refreshQueueItems()
    }
    func enqueue(_ file: URL, lesson: String) {
        guard enabled else { return }
        guard let credentials else { status = "录课已在本机保存，请先登录百度网盘"; return }
        guard destination.hasPrefix("/"), destination.utf8.count <= 2048, jobs.count < 64, let root = RecordingFolderPreferences.shared.folder,
              file.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path else { status = "待传队列已满或目录已变，录课仍在本机"; return }
        guard !jobs.contains(where: { $0.file == file.lastPathComponent && $0.account == credentials.account }) else { return }
        jobs.append(Job(file: file.lastPathComponent, account: credentials.account, directory: destination, lesson: lesson))
        do { try persistQueue(); startUploads() } catch { status = "待传状态保存失败，录课仍在本机" }
    }
    private func endUploadActivity() {
        if let uploadActivity {
            ProcessInfo.processInfo.endActivity(uploadActivity)
            self.uploadActivity = nil
        }
    }
    private func cancelUploads() {
        workerID = UUID(); worker?.cancel(); worker = nil
        isUploading = false; activeFile = nil; activeSnapshot = nil
        endUploadActivity()
        refreshQueueItems()
    }
    func clearPendingUploads() {
        cancelUploads(); let previous = jobs; jobs = []
        do { try persistQueue(); status = "已清除待传记录，本地录像和网盘文件均保留" }
        catch { jobs = previous; refreshQueueItems(); status = "待传记录未能清除，请检查本地目录权限" }
    }
    func removeJob(id: String) {
        guard let index = jobs.firstIndex(where: { ($0.account + "|" + $0.file) == id }) else { return }
        let removingActive = isUploading && activeFile == jobs[index].file
        if removingActive { cancelUploads() }
        let previous = jobs
        let removedFile = jobs[index].file
        jobs.remove(at: index)
        do {
            try persistQueue()
            status = "已移除待传项（本地文件已保留）：" + removedFile
            startUploads()
        } catch {
            jobs = previous
            refreshQueueItems()
            status = "无法移除待传项，请检查本地目录权限"
        }
    }
    func removeMissingJobs() {
        guard let root = RecordingFolderPreferences.shared.folder else { return }
        let previous = jobs
        jobs.removeAll { job in
            let url = root.appendingPathComponent(job.file)
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            return values?.isSymbolicLink == true || values?.isRegularFile != true
        }
        guard jobs.count != previous.count else { return }
        do {
            try persistQueue()
            status = "已清理 \(previous.count - jobs.count) 条失效记录，继续上传其余录课"
            startUploads()
        } catch {
            jobs = previous
            refreshQueueItems()
            status = "无法保存待传状态"
        }
    }
    func retryJob(id: String) {
        guard let index = jobs.firstIndex(where: { ($0.account + "|" + $0.file) == id }) else { return }
        jobs[index].attempts = 0
        jobs[index].lastError = nil
        do { try persistQueue(); startUploads() } catch { status = "无法保存待传状态" }
    }
    func retryUploads() {
        for index in jobs.indices {
            jobs[index].attempts = 0
            jobs[index].lastError = nil
        }
        do { try persistQueue(); startUploads() } catch { status = "无法保存待传状态" }
    }
    private func updateProgress(file: String, snapshot: BaiduTransport.UploadSnapshot, id: UUID) {
        guard workerID == id, activeFile == file else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let phaseChanged = activeSnapshot?.phase != snapshot.phase || activeSnapshot?.currentSlice != snapshot.currentSlice
        guard phaseChanged || now - lastUIProgressAt >= 0.12 || snapshot.sentBytes == snapshot.totalBytes else { return }
        lastUIProgressAt = now
        activeSnapshot = snapshot
        refreshQueueItems()
    }
    private func nextUploadIndex(in root: URL, account: String) -> Int? {
        for index in jobs.indices {
            guard jobs[index].account == account else { continue }
            guard jobs[index].attempts < 3 else { continue }
            let url = root.appendingPathComponent(jobs[index].file)
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            if values?.isSymbolicLink != true, values?.isRegularFile == true {
                return index
            } else {
                jobs[index].attempts = 3
                jobs[index].lastError = "本地文件不存在或已移走"
            }
        }
        return nil
    }
    private func startUploads() {
        guard worker == nil, !authenticating, enabled, let currentAccount = credentials?.account, !jobs.isEmpty else {
            refreshQueueItems()
            return
        }
        let id = UUID(); workerID = id
        if uploadActivity == nil {
            uploadActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "百度网盘录课后台稳定上传"
            )
        }
        worker = Task {
            defer {
                if workerID == id {
                    worker = nil
                    isUploading = false
                    activeFile = nil
                    activeSnapshot = nil
                    endUploadActivity()
                    refreshQueueItems()
                }
            }
            while !Task.isCancelled, enabled, let account = credentials?.account, account == currentAccount {
                guard let root = RecordingFolderPreferences.shared.folder else {
                    status = "请先选择录课文件夹"
                    return
                }
                let previousSnapshot = jobs.map { "\($0.file):\($0.attempts):\($0.lastError ?? "")" }
                guard let jobIndex = nextUploadIndex(in: root, account: account) else {
                    if jobs.map({ "\($0.file):\($0.attempts):\($0.lastError ?? "")" }) != previousSnapshot {
                        try? persistQueue()
                    } else {
                        refreshQueueItems()
                    }
                    if jobs.contains(where: { $0.account != account }) {
                        status = "部分待传录课属于另一百度网盘账户"
                    } else if !jobs.isEmpty {
                        status = "部分文件未完成（可打开上传列表重试或移除缺失项）"
                    }
                    return
                }
                let job = jobs[jobIndex]
                let jobKey = job.account + "|" + job.file
                do {
                    let file = root.appendingPathComponent(job.file)
                    let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                    guard values.isSymbolicLink != true, values.isRegularFile == true else { throw DriveError.message("本地文件不存在或已移走") }
                    let stamp = try BaiduTransport.localStamp(file)
                    isUploading = true
                    activeFile = job.file
                    activeSnapshot = BaiduTransport.UploadSnapshot(phase: .hashing, sentBytes: 0, totalBytes: stamp.size, currentSlice: 0, totalSlices: 0, bytesPerSecond: 0)
                    lastUIProgressAt = 0
                    refreshQueueItems()
                    let access = try await token()
                    status = "正在上传：" + job.file
                    var directory = BaiduTransport.recordingDirectory(for: job.directory)
                    if directory == BaiduTransport.defaultDestination {
                        directory = try await BaiduTransport.ensureLessonDirectory(parent: "/", name: BaiduTransport.recordingsFolder, token: access)
                    }
                    if let lesson = job.lesson {
                        directory = try await BaiduTransport.ensureLessonDirectory(parent: directory, name: lesson, token: access)
                    }
                    let targetFile = job.file
                    weak let weakDrive = self
                    try await BaiduTransport.upload(
                        file,
                        directory: directory,
                        token: access,
                        tokenProvider: {
                            guard let drive = weakDrive else { throw CancellationError() }
                            return try await drive.token()
                        },
                        onProgress: { snapshot in
                            Task { @MainActor in
                                weakDrive?.updateProgress(file: targetFile, snapshot: snapshot, id: id)
                            }
                        }
                    )
                    try Task.checkCancellation(); guard workerID == id else { return }
                    guard let doneIndex = jobs.firstIndex(where: { ($0.account + "|" + $0.file) == jobKey }) else { continue }
                    let finishedJob = jobs.remove(at: doneIndex)
                    isUploading = false
                    activeFile = nil
                    activeSnapshot = nil
                    do { try persistQueue() } catch { jobs.insert(finishedJob, at: min(doneIndex, jobs.count)); throw DriveError.message("上传完成但本地待传状态未能保存，请检查磁盘") }
                    var deletedLocal = false
                    do {
                        try BaiduTransport.removeUploadedFile(file, matching: stamp)
                        deletedLocal = true
                        status = "百度网盘已保存，本地文件已删除：" + job.file
                    } catch {
                        status = "百度网盘已保存，本地删除失败，请手动清理：" + job.file
                    }
                    recentCompleted.insert(
                        CompletedItem(file: job.file, remoteDirectory: directory, fileSize: stamp.size, finishedAt: Date(), localDeleted: deletedLocal),
                        at: 0
                    )
                    if recentCompleted.count > 20 { recentCompleted.removeLast(recentCompleted.count - 20) }
                } catch is CancellationError {
                    return
                } catch {
                    guard workerID == id, !Task.isCancelled,
                          let failIndex = jobs.firstIndex(where: { ($0.account + "|" + $0.file) == jobKey }) else { return }
                    isUploading = false
                    activeFile = nil
                    activeSnapshot = nil
                    jobs[failIndex].attempts += 1
                    jobs[failIndex].lastError = error.localizedDescription
                    try? persistQueue()
                    status = "\(job.file)：\(error.localizedDescription)"
                    if jobs[failIndex].attempts < 3 {
                        try? await Task.sleep(nanoseconds: UInt64(jobs[failIndex].attempts * 2) * 1_000_000_000)
                    }
                }
            }
        }
    }
}

private enum BaiduByteFormat {
    static func size(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 MB" }
        if bytes >= 1024 * 1024 * 1024 {
            return String(format: "%.2f GB", Double(bytes) / (1024 * 1024 * 1024))
        }
        return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 1024 else { return "" }
        if bytesPerSecond >= 1024 * 1024 {
            return String(format: "%.1f MB/s", bytesPerSecond / (1024 * 1024))
        }
        return String(format: "%.0f KB/s", bytesPerSecond / 1024)
    }

    static func eta(remainingBytes: Int64, bytesPerSecond: Double) -> String {
        guard remainingBytes > 0, bytesPerSecond > 20 * 1024 else { return "" }
        let seconds = Int(ceil(Double(remainingBytes) / bytesPerSecond))
        if seconds < 60 { return "约 \(seconds) 秒" }
        let minutes = seconds / 60
        let remSec = seconds % 60
        return minutes >= 60 ? String(format: "约 %d 小时 %d 分", minutes / 60, minutes % 60) : "约 \(minutes) 分 \(remSec) 秒"
    }
}

struct BaiduUploadProgressButton: View {
    @ObservedObject private var drive = BaiduDrive.shared
    @State private var showSheet = false
    var compact = false

    private var buttonTitle: String {
        if drive.isUploading, let snap = drive.activeSnapshot {
            let pct = Int((snap.fraction * 100).rounded())
            return compact ? "网盘 \(pct)%" : "网盘上传 \(pct)%"
        }
        if drive.pendingCount > 0 {
            if drive.pausedCount > 0 {
                return compact ? "网盘待处理(\(drive.pendingCount))" : "网盘上传 · 待处理 \(drive.pendingCount)"
            }
            return compact ? "网盘待传(\(drive.pendingCount))" : "网盘上传（待传 \(drive.pendingCount)）"
        }
        return compact ? "网盘上传" : "网盘上传进度"
    }

    private var symbolName: String {
        if drive.isUploading { return "icloud.and.arrow.up.fill" }
        if drive.pausedCount > 0 { return "exclamationmark.icloud.fill" }
        if drive.pendingCount > 0 { return "icloud.and.arrow.up" }
        return "icloud"
    }

    var body: some View {
        Button {
            drive.refreshQueueItems()
            showSheet = true
        } label: {
            Label {
                Text(buttonTitle).monospacedDigit()
            } icon: {
                Image(systemName: symbolName)
                    .foregroundStyle(drive.isUploading ? Color.accentColor : (drive.pausedCount > 0 ? Color.orange : Color.secondary))
            }
        }
        .buttonStyle(AppGlassButtonStyle(selected: drive.isUploading, compact: compact))
        .help("查看百度网盘录课上传进度与队列管理")
        .sheet(isPresented: $showSheet) {
            BaiduUploadProgressSheet()
                .focusEffectDisabled()
        }
    }
}

struct BaiduUploadProgressSheet: View {
    @ObservedObject private var drive = BaiduDrive.shared
    @ObservedObject private var folderPrefs = RecordingFolderPreferences.shared
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClearAll = false

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("百度网盘上传进度").font(.system(size: 22, weight: .bold))
                    Text(drive.loggedIn
                         ? "账号：\(drive.accountName.isEmpty ? "已授权" : drive.accountName) · 目标目录：\(drive.destination)"
                         : "尚未登录百度网盘（请在「设置 → 百度网盘录课」登录）")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if drive.loggedIn {
                    Toggle("自动上传", isOn: $drive.enabled)
                        .toggleStyle(OrnamentalToggleStyle())
                }
                Button("完成") { dismiss() }
                    .buttonStyle(AppGlassButtonStyle())
            }

            HStack(spacing: 10) {
                Circle()
                    .fill(drive.isUploading ? Color.green : (drive.pausedCount > 0 ? Color.orange : Color.secondary))
                    .frame(width: 8, height: 8)
                Text(drive.status)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                if drive.missingFileCount > 0 {
                    Button("清理缺失文件记录(\(drive.missingFileCount))") { drive.removeMissingJobs() }
                }
                if drive.pendingCount > 0 {
                    Button("全部重试") { drive.retryUploads() }
                        .disabled(!drive.loggedIn || !drive.enabled)
                    Button("清空队列") { confirmClearAll = true }
                }
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if drive.queueItems.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "checkmark.icloud")
                                .font(.system(size: 36, weight: .light))
                                .foregroundStyle(.secondary)
                            Text("当前没有待上传的录课文件").font(.headline)
                            Text(drive.enabled
                                 ? "每段录课保存完成后会自动加入此队列并在后台稳定分片上传。"
                                 : "开启右上角「自动上传」后，新保存的录课会自动上传至百度网盘。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                    } else {
                        Text("上传队列（共 \(drive.queueItems.count) 个文件）")
                            .font(.subheadline.weight(.semibold))
                        ForEach(drive.queueItems) { item in
                            queueRow(item)
                        }
                    }

                    if !drive.recentCompleted.isEmpty {
                        Divider().padding(.vertical, 4)
                        Text("本次运行已完成（\(drive.recentCompleted.count)）")
                            .font(.subheadline.weight(.semibold))
                        ForEach(drive.recentCompleted) { done in
                            HStack(spacing: 10) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(done.file).font(.system(size: 14, weight: .medium)).lineLimit(1)
                                    Text("\(BaiduByteFormat.size(done.fileSize)) · 已存入 \(done.remoteDirectory) · \(done.localDeleted ? "本地缓存已自动清理" : "本地文件保留")")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text(Self.timeFormatter.string(from: done.finishedAt))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            .padding(10)
                            .background(.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }

            HStack {
                Text("说明：单块 4 MB 校验上传，网络抖动单块自动重试 3 次；移除队列记录不会删除本地已保存的 MP4 录像。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let folder = folderPrefs.folder {
                    Button("打开本地录课文件夹") { NSWorkspace.shared.open(folder) }
                        .font(.caption)
                }
            }
        }
        .padding(24)
        .frame(width: 680, height: 520)
        .background(AppPaperBackground())
        .onAppear { drive.refreshQueueItems() }
        .confirmationDialog("清空所有待传记录？本地已保存的录像和网盘文件均会完整保留。", isPresented: $confirmClearAll) {
            Button("清空待传记录", role: .destructive) { drive.clearPendingUploads() }
            Button("取消", role: .cancel) {}
        }
    }

    @ViewBuilder private func queueRow(_ item: BaiduDrive.QueueItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: item.isUploading ? "arrow.up.circle.fill" : (!item.fileExists ? "questionmark.folder.fill" : (item.attempts >= 3 ? "pause.circle.fill" : "clock.fill")))
                    .font(.system(size: 18))
                    .foregroundStyle(item.isUploading ? Color.accentColor : (!item.fileExists || item.attempts >= 3 ? Color.orange : Color.secondary))
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.file).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text("目标：\(item.remoteDirectory) · 大小：\(item.fileExists || item.fileSize > 0 ? BaiduByteFormat.size(item.fileSize) : "本地文件缺失")")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if item.isUploading, let snap = item.snapshot {
                    Text("\(Int((snap.fraction * 100).rounded()))%")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .monospacedDigit()
                } else {
                    HStack(spacing: 8) {
                        if item.fileExists {
                            Button("重试") { drive.retryJob(id: item.id) }
                                .disabled(!drive.loggedIn || !drive.enabled)
                        }
                        Button("移除") { drive.removeJob(id: item.id) }
                    }
                }
            }

            if item.isUploading, let snap = item.snapshot {
                ProgressView(value: snap.fraction)
                    .progressViewStyle(.linear)
                HStack(spacing: 10) {
                    Text(snap.phase.rawValue)
                        .fontWeight(.medium)
                    Text("\(BaiduByteFormat.size(snap.sentBytes)) / \(BaiduByteFormat.size(snap.totalBytes))")
                        .monospacedDigit()
                    if snap.totalSlices > 0 {
                        Text("分片 \(snap.currentSlice)/\(snap.totalSlices)")
                            .monospacedDigit()
                    }
                    let speedText = BaiduByteFormat.speed(snap.bytesPerSecond)
                    if !speedText.isEmpty && snap.phase == .uploading {
                        Text(speedText).monospacedDigit()
                    }
                    let etaText = BaiduByteFormat.eta(remainingBytes: snap.totalBytes - snap.sentBytes, bytesPerSecond: snap.bytesPerSecond)
                    if !etaText.isEmpty && snap.phase == .uploading {
                        Text("剩余" + etaText).monospacedDigit()
                    }
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if !item.fileExists {
                Text("本地录课目录中已找不到此文件（可能已被手动移动或删除），已自动跳过，点击右侧「移除」即可清理此条记录。")
                    .font(.caption).foregroundStyle(.orange)
            } else if let err = item.lastError, !err.isEmpty {
                Text("\(item.attempts >= 3 ? "已暂停（连续失败 3 次）" : "等待重试（第 \(item.attempts) 次失败）")：\(err)")
                    .font(.caption).foregroundStyle(item.attempts >= 3 ? .orange : .secondary)
            } else if !drive.enabled {
                Text("自动上传已关闭，开启后将自动排队上传").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("排队等待上传…").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct BaiduDriveSettings: View {
    @ObservedObject private var drive = BaiduDrive.shared
    @State private var choosing = false
    @State private var confirmClear = false
    @State private var newDirectory = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("登录百度网盘") { drive.login(qr: false) }.disabled(drive.authenticating)
                Button("二维码登录") { drive.login(qr: true) }.disabled(drive.authenticating)
                if drive.loggedIn { Button("退出登录") { drive.logout() } }
                Spacer()
                BaiduUploadProgressButton()
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("百度应用的OAuth授权回调页地址").font(.caption)
                Text(verbatim: BaiduDrive.callback).font(.caption.monospaced()).textSelection(.enabled)
                Button("复制回调地址") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(BaiduDrive.callback, forType: .string) }
                Text("出现 redirect_uri_mismatch 时，请在百度网盘开放平台对应应用的安全设置中保存上面的完整地址；普通登录和二维码登录使用同一地址。").font(.caption).foregroundStyle(.secondary)
            }
            Toggle("录课完成后上传百度网盘", isOn: $drive.enabled).disabled(!drive.loggedIn)
            HStack { Text("网盘目录：" + drive.destination).lineLimit(2); Button("选择网盘目录") { choosing = true; drive.browse("/") }.disabled(!drive.loggedIn) }
            if drive.isUploading, let snap = drive.activeSnapshot, let file = drive.activeFile {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("\(snap.phase.rawValue)：\(file)").font(.caption).lineLimit(1)
                        Spacer()
                        Text("\(Int((snap.fraction * 100).rounded()))%").font(.caption.monospacedDigit())
                    }
                    ProgressView(value: snap.fraction).progressViewStyle(.linear)
                }
            } else {
                Text(drive.status).font(.caption).foregroundStyle(.secondary)
            }
            if drive.pendingCount > 0 { HStack { Text("待传 \(drive.pendingCount) 个录课文件"); Button("重试上传") { drive.retryUploads() }; Button("清除待传") { confirmClear = true } } }
            Text("录课从本机直接上传百度网盘，不经过投屏服务器。约3.5GB自动分段；每次上传先创建或确认同名课程文件夹，把分段放入其中。默认目标为 /投屏录课；确认上传成功自动删除本地文件，失败则保留。当前单文件最多4GB；授权有效期内自动续期。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .confirmationDialog("清除待传记录？本地录像和网盘文件均保留。", isPresented: $confirmClear) {
            Button("清除待传记录", role: .destructive) { drive.clearPendingUploads() }
            Button("取消", role: .cancel) {}
        }
        .sheet(isPresented: $choosing) {
            VStack(alignment: .leading, spacing: 14) {
                Text("选择网盘目标目录").font(.title2)
                Text(drive.browserPath).textSelection(.enabled)
                Button("上一级") { drive.browse((drive.browserPath as NSString).deletingLastPathComponent.isEmpty ? "/" : (drive.browserPath as NSString).deletingLastPathComponent) }
                List(drive.directories, id: \.path) { item in Button { drive.browse(item.path) } label: { Label(item.name, systemImage: "folder") } }.frame(minHeight: 220)
                HStack { TextField("新建目录名字", text: $newDirectory); Button("新建目录") { drive.createDirectory(newDirectory) }.disabled(drive.loadingDirectory) }
                if drive.loadingDirectory {
                    Text("正在读取或创建目录…").font(.caption)
                } else if let error = drive.directoryError {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                } else if drive.directories.isEmpty {
                    Text("此处没有可见的子目录").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("取消") { choosing = false }
                    Button("使用默认 /投屏录课") { drive.destination = BaiduTransport.defaultDestination; choosing = false }
                    Spacer()
                    Button("保存到此目录") { drive.destination = drive.browserPath; choosing = false }
                        .disabled(drive.browserPath == "/" || drive.loadingDirectory || drive.directoryError != nil)
                }
            }.padding(28).frame(width: 540, height: 460)
        }
    }
}
