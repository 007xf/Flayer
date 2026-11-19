import Foundation

/// A local file opened through HostFileOpen/HostFileCreate.
final class ScriptFileHandle {
    let url: URL
    let handle: FileHandle
    let writable: Bool

    init(url: URL, handle: FileHandle, writable: Bool) {
        self.url = url
        self.handle = handle
        self.writable = writable
    }

    func close() {
        try? handle.close()
    }
}

/// Result of a HostOpenHTTP request.
struct ScriptHTTPResult {
    var status: Int
    var content: String
    var header: String

    static let empty = ScriptHTTPResult(status: 0, content: "", header: "")
}

// MARK: - File / HTTP / storage support for ScriptWorker

extension ScriptWorker {
    // MARK: Sandbox paths

    var extensionDataFolder: URL {
        configFolder.appendingPathComponent("extension-data", isDirectory: true)
    }

    private var sanitizedID: String {
        info.id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: " ", with: "_")
    }

    private var storageURL: URL {
        extensionDataFolder.appendingPathComponent(sanitizedID + ".json")
    }

    /// Resolves a config-folder relative path, rejecting absolute paths and ../
    func resolveConfigPath(_ relative: String) -> URL? {
        var cleaned = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        guard !cleaned.hasPrefix("/") && !cleaned.hasPrefix("\\") else { return nil }
        cleaned = cleaned.replacingOccurrences(of: "\\", with: "/")
        let components = cleaned.split(separator: "/")
        guard !components.contains(where: { $0 == ".." }) else { return nil }
        let url = configFolder.appendingPathComponent(cleaned).standardizedFileURL
        let root = configFolder.standardizedFileURL.path
        guard url.path == root || url.path.hasPrefix(root + "/") else { return nil }
        return url
    }

    /// Read access policy: media/subtitles/images are readable by extensions;
    /// arbitrary files require ExtensionSettings.allowFileSystem.
    func isReadAllowed(_ url: URL) -> Bool {
        if sandbox.allowFileSystem { return true }
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        for folder in [configFolder, scriptFolder] {
            let root = folder.resolvingSymlinksInPath().standardizedFileURL.path
            if path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/") { return true }
        }
        let readableExtensions: Set<String> = [
            "mkv", "mp4", "avi", "mov", "webm", "flv", "ts", "m2ts", "wmv", "mpg", "mpeg",
            "vob", "rmvb", "ogv", "3gp", "m4v", "mka", "mp3", "flac", "m4a", "aac", "wav",
            "ogg", "opus", "wma", "ape", "ac3", "dts", "srt", "ass", "ssa", "vtt", "smi",
            "sub", "json", "xml", "html", "htm", "txt", "ini", "png", "jpg", "jpeg", "gif", "webp"
        ]
        if readableExtensions.contains(url.pathExtension.lowercased()) { return true }
        log(.warning, "sandbox: read denied for " + path + " (enable Extensions > allow file system)")
        return false
    }

    // MARK: Temp storage (HostSaveString / HostSaveInteger)

    func loadStorage() {
        guard !storageLoaded else { return }
        storageLoaded = true
        try? FileManager.default.createDirectory(at: extensionDataFolder, withIntermediateDirectories: true)
        guard let data = try? Data(contentsOf: storageURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let strings = object["strings"] as? [String: String] { stringStorage = strings }
        if let integers = object["integers"] as? [String: Int] { integerStorage = integers }
    }

    func saveStorage() {
        guard storageLoaded else { return }
        let object: [String: Any] = ["strings": stringStorage, "integers": integerStorage]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        try? FileManager.default.createDirectory(at: extensionDataFolder, withIntermediateDirectories: true)
        try? data.write(to: storageURL, options: .atomic)
    }

    func saveString(key: String, value: String) -> Bool {
        loadStorage()
        stringStorage[key] = value
        saveStorage()
        return true
    }

    func loadString(key: String, defaultValue: String = "") -> String {
        loadStorage()
        return stringStorage[key] ?? defaultValue
    }

    func saveInteger(key: String, value: Int) -> Bool {
        loadStorage()
        integerStorage[key] = value
        saveStorage()
        return true
    }

    func loadInteger(key: String, defaultValue: Int = 0) -> Int {
        loadStorage()
        return integerStorage[key] ?? defaultValue
    }

    // MARK: File existence / folders

    func fileExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        if path.hasPrefix("/") || path.hasPrefix("~") {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard isReadAllowed(url) else { return false }
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
        guard let url = resolveConfigPath(path) else { return false }
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    func folderExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        if path.hasPrefix("/") || path.hasPrefix("~") {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard isReadAllowed(url) else { return false }
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        guard let url = resolveConfigPath(path) else { return false }
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    func createFolder(_ relative: String) -> Bool {
        guard let url = resolveConfigPath(relative) else {
            log(.error, "sandbox: HostFolderCreate denied for " + relative)
            return false
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return true
        } catch {
            log(.error, "HostFolderCreate failed: " + error.localizedDescription)
            return false
        }
    }

    func deleteFolder(_ relative: String) -> Bool {
        guard let url = resolveConfigPath(relative) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            log(.error, "HostFolderDelete failed: " + error.localizedDescription)
            return false
        }
    }

    func deleteFile(_ relative: String) -> Bool {
        guard let url = resolveConfigPath(relative) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            log(.error, "HostFileDelete failed: " + error.localizedDescription)
            return false
        }
    }

    // MARK: File handles

    private func allocateHandle() -> UInt {
        let handle = nextHandle
        nextHandle += 1
        return handle
    }

    func openFile(_ path: String, writable: Bool) -> UInt {
        let url: URL
        if writable {
            guard let configPath = resolveConfigPath(path) else {
                log(.error, "sandbox: HostFileCreate denied for " + path)
                return 0
            }
            try? FileManager.default.createDirectory(at: configPath.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: configPath.path) {
                FileManager.default.createFile(atPath: configPath.path, contents: nil)
            }
            url = configPath
        } else {
            let candidate = path.hasPrefix("/") || path.hasPrefix("~")
                ? URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                : (resolveConfigPath(path) ?? URL(fileURLWithPath: path))
            guard isReadAllowed(candidate) else { return 0 }
            url = candidate
        }
        do {
            let handle: FileHandle
            if writable {
                handle = try FileHandle(forUpdating: url)
                try handle.seek(toOffset: 0)
            } else {
                handle = try FileHandle(forReadingFrom: url)
            }
            let fileHandle = ScriptFileHandle(url: url, handle: handle, writable: writable)
            let id = allocateHandle()
            fileHandles[id] = fileHandle
            return id
        } catch {
            log(.error, "HostFileOpen failed for " + path + ": " + error.localizedDescription)
            return 0
        }
    }

    func closeFile(_ id: UInt) {
        fileHandles[id]?.close()
        fileHandles.removeValue(forKey: id)
    }

    func readFileData(_ id: UInt, count: Int) -> Data {
        guard count > 0, let fileHandle = fileHandles[id] else { return Data() }
        do {
            if let data = try fileHandle.handle.read(upToCount: count) { return data }
        } catch {
            log(.error, "HostFileRead failed: " + error.localizedDescription)
        }
        return Data()
    }

    /// Reads 1/2/4/8 bytes little-endian (HostFileReadBYTE/WORD/DWORD/QWORD).
    func readFileInteger(_ id: UInt, byteCount: Int) -> UInt64 {
        let data = readFileData(id, count: byteCount)
        var value: UInt64 = 0
        for (index, byte) in data.enumerated() where index < 8 {
            value |= UInt64(byte) << (8 * UInt64(index))
        }
        return value
    }

    func writeFileData(_ id: UInt, data: Data) -> Int {
        guard let fileHandle = fileHandles[id], fileHandle.writable else { return 0 }
        do {
            try fileHandle.handle.write(contentsOf: data)
            return data.count
        } catch {
            log(.error, "HostFileWrite failed: " + error.localizedDescription)
            return 0
        }
    }

    func writeFileInteger(_ id: UInt, value: UInt64, byteCount: Int) -> Int {
        var bytes: [UInt8] = []
        for index in 0..<byteCount {
            bytes.append(UInt8((value >> (8 * UInt64(index))) & 0xFF))
        }
        return writeFileData(id, data: Data(bytes))
    }

    func seekFile(_ id: UInt, offset: Int64, from origin: Int) -> Int64 {
        guard let fileHandle = fileHandles[id] else { return 0 }
        do {
            switch origin {
            case 1:
                let current = Int64(try fileHandle.handle.offset())
                try fileHandle.handle.seek(toOffset: UInt64(max(0, current + offset)))
            case 2:
                let size = Int64(try fileHandle.handle.seekToEnd())
                try fileHandle.handle.seek(toOffset: UInt64(max(0, size + offset)))
            default:
                try fileHandle.handle.seek(toOffset: UInt64(max(0, offset)))
            }
            return Int64(try fileHandle.handle.offset())
        } catch {
            log(.error, "HostFileSeek failed: " + error.localizedDescription)
            return 0
        }
    }

    func fileLength(_ id: UInt) -> Int64 {
        guard let fileHandle = fileHandles[id] else { return 0 }
        if let size = try? fileHandle.handle.seekToEnd() {
            try? fileHandle.handle.seek(toOffset: 0)
            return Int64(size)
        }
        return 0
    }

    func setFileLength(_ id: UInt, length: Int64) -> Int64 {
        guard let fileHandle = fileHandles[id], fileHandle.writable else { return 0 }
        do {
            try fileHandle.handle.truncate(atOffset: UInt64(max(0, length)))
            return length
        } catch {
            log(.error, "HostFileSetLength failed: " + error.localizedDescription)
            return 0
        }
    }

    // MARK: HTTP

    func setURLOverride(url: String, key: String, value: String) {
        var overrides = urlHeaderOverrides[url] ?? [:]
        overrides[key] = value
        urlHeaderOverrides[url] = overrides
    }

    func overrides(for url: String) -> [String: String] {
        urlHeaderOverrides[url] ?? [:]
    }

    func cookieHost() -> String {
        if !accountURL.isEmpty, let host = URL(string: accountURL)?.host { return host }
        if !accountDomain.isEmpty,
           let first = accountDomain.split(separator: ";").first {
            return String(first).trimmingCharacters(in: .whitespaces)
        }
        return ""
    }

    func cookieString() -> String {
        ScriptDataUtils.cookieString(for: cookieHost())
    }

    /// Synchronous HTTP(S) request backing HostUrlGetString/HostOpenHTTP.
    func httpRequest(urlString: String,
                     userAgent: String,
                     headers: String,
                     postData: String,
                     noCookie: Bool) -> ScriptHTTPResult {
        guard sandbox.allowNetwork else {
            log(.warning, "network denied for " + urlString + " (enable Extensions > allow network)")
            return .empty
        }
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            log(.error, "HostUrlGetString invalid url: " + urlString)
            return .empty
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpShouldHandleCookies = !noCookie
        if !postData.isEmpty {
            request.httpMethod = "POST"
            request.httpBody = Data(postData.utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        }
        let defaultAgent = NetworkSettings.defaultUserAgent
        request.setValue(userAgent.isEmpty ? defaultAgent : userAgent, forHTTPHeaderField: "User-Agent")
        for line in headers.components(separatedBy: CharacterSet.newlines) {
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                request.setValue(parts[1].trimmingCharacters(in: .whitespaces),
                                 forHTTPHeaderField: parts[0].trimmingCharacters(in: .whitespaces))
            }
        }
        for (key, value) in overrides(for: urlString) {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let semaphore = DispatchSemaphore(value: 0)
        var responseData: Data = Data()
        var statusCode = 0
        var headerText = ""
        var failure: String?
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error { failure = error.localizedDescription }
            if let http = response as? HTTPURLResponse {
                statusCode = http.statusCode
                var lines = ["HTTP/1.1 " + String(http.statusCode)]
                for (key, value) in http.allHeaderFields {
                    lines.append(String(describing: key) + ": " + String(describing: value))
                }
                headerText = lines.joined(separator: "\r\n")
            }
            responseData = data ?? Data()
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + 25) == .timedOut {
            task.cancel()
            log(.error, "HostUrlGetString timeout: " + urlString)
            return .empty
        }
        if let failure {
            log(.error, "HostUrlGetString failed: " + failure)
            return ScriptHTTPResult(status: statusCode, content: "", header: headerText)
        }
        let content = ClassicText.decodeText(data: responseData)
        return ScriptHTTPResult(status: statusCode, content: content, header: headerText)
    }

    func openHTTP(url: String, userAgent: String, headers: String, postData: String, noCookie: Bool) -> UInt {
        let result = httpRequest(urlString: url, userAgent: userAgent, headers: headers, postData: postData, noCookie: noCookie)
        let id = allocateHandle()
        httpHandles[id] = result
        return id
    }

    func closeHTTP(_ id: UInt) {
        httpHandles.removeValue(forKey: id)
    }

    func httpContent(_ id: UInt) -> String { httpHandles[id]?.content ?? "" }
    func httpHeader(_ id: UInt) -> String { httpHandles[id]?.header ?? "" }
    func httpStatus(_ id: UInt) -> Int { httpHandles[id]?.status ?? 0 }

    // MARK: Conversion helpers

    /// Converts raw file bytes to a JavaScript string preserving binary data
    /// (UTF-8 when valid, ISO-8859-1 otherwise).
    func stringFromFileBytes(_ data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }
}
