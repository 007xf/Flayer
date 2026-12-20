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

    /// Stable per-extension namespace. Distinct identifiers never share a punctuation-normalised name.
    var extensionDataFolder: URL {
        let id = ScriptDataUtils.hashHex(Data(info.id.utf8), algorithm: .sha256)
        return configFolder.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent("v2-" + id, isDirectory: true)
    }

    private func prepareStore() -> Bool {
        guard resolveConfigPath(".") != nil else { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: extensionDataFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: extensionDataFolder.path)
            return true
        } catch { return false }
    }

    private func inside(_ url: URL, root: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let trusted = root.standardizedFileURL.path
        return path == trusted || path.hasPrefix(trusted + "/")
    }

    func resolveConfigPath(_ relative: String) -> URL? {
        let name = relative.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\0"),
              !name.split(separator: "/").contains("..") else { return nil }
        let root = extensionDataFolder
        // Reject links in any existing component, including a dangling link before a write.
        var cursor = root
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: root.path)) == nil else { return nil }
        for part in name.split(separator: "/") where part != "." {
            cursor.appendPathComponent(String(part))
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: cursor.path)) == nil else { return nil }
        }
        guard inside(cursor, root: root) else { return nil }
        return cursor
    }

    func isReadAllowed(_ url: URL) -> Bool {
        if sandbox.allowFileSystem { return true }
        // Installed script resources, its own store and exactly the selected local media only.
        if inside(url, root: extensionDataFolder) || inside(url, root: scriptFolder.resolvingSymlinksInPath()) { return true }
        guard let media = URL(string: snapshot.sourceURL), media.isFileURL else { return false }
        return media.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL.resolvingSymlinksInPath()
    }

    static func allowedCommand(_ raw: String) -> String? {
        let media: [CommandID] = [.playPause, .stop, .playSpeedUp, .playSpeedDown, .resetSpeed,
                                  .seekForward, .seekBackward, .nextFile, .prevFile, .repeatMode,
                                  .abRepeat, .shuffle, .volumeUp, .volumeDown, .mute, .fullscreen]
        if raw.hasPrefix("volume="), let number = Double(raw.dropFirst(7)), number.isFinite, (0...1).contains(number) {
            return "volume=" + String(number)
        }
        return media.first { $0.rawValue.caseInsensitiveCompare(raw) == .orderedSame }?.rawValue
    }

    // MARK: Temp storage (HostSaveString / HostSaveInteger)

    func loadStorage() {
        guard !storageLoaded else { return }
        storageLoaded = true
        guard let url = resolveConfigPath("state.json") else { return }
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let strings = object["strings"] as? [String: String] { stringStorage = strings }
        if let integers = object["integers"] as? [String: Int] { integerStorage = integers }
    }

    @discardableResult
    func saveStorage() -> Bool {
        guard storageLoaded, prepareStore(), let url = resolveConfigPath("state.json") else { return false }
        let object: [String: Any] = ["strings": stringStorage, "integers": integerStorage]
        do {
            let data = try JSONSerialization.data(withJSONObject: object)
            try data.write(to: url, options: .atomic)
            return true
        } catch { return false }
    }

    func saveString(key: String, value: String) -> Bool {
        loadStorage()
        let prior = stringStorage.updateValue(value, forKey: key)
        if saveStorage() { return true }; stringStorage[key] = prior; return false
    }

    func loadString(key: String, defaultValue: String = "") -> String {
        loadStorage()
        return stringStorage[key] ?? defaultValue
    }

    func saveInteger(key: String, value: Int) -> Bool {
        loadStorage()
        let prior = integerStorage.updateValue(value, forKey: key)
        if saveStorage() { return true }; integerStorage[key] = prior; return false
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
        guard prepareStore(), let url = resolveConfigPath(relative) else {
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
        guard let url = resolveConfigPath(relative), url.path != extensionDataFolder.path else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            log(.error, "HostFolderDelete failed: " + error.localizedDescription)
            return false
        }
    }

    func deleteFile(_ relative: String) -> Bool {
        guard let url = resolveConfigPath(relative), url.path != extensionDataFolder.path else { return false }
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
            guard prepareStore(), let configPath = resolveConfigPath(path) else {
                log(.error, "sandbox: HostFileCreate denied for " + path)
                return 0
            }
            try? FileManager.default.createDirectory(at: configPath.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: configPath.path) {
                FileManager.default.createFile(atPath: configPath.path, contents: nil)
            }
            url = configPath
        } else {
            let candidate: URL?
            if path.hasPrefix("/") || path.hasPrefix("~") {
                candidate = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            } else { candidate = resolveConfigPath(path) }
            guard let candidate, isReadAllowed(candidate) else { return 0 }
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
        guard (1...(16 * 1024 * 1024)).contains(count), let fileHandle = fileHandles[id] else { return Data() }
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
                let (position, overflow) = current.addingReportingOverflow(offset)
                guard !overflow else { return 0 }
                try fileHandle.handle.seek(toOffset: UInt64(max(0, position)))
            case 2:
                let size = Int64(try fileHandle.handle.seekToEnd())
                let (position, overflow) = size.addingReportingOverflow(offset)
                guard !overflow else { return 0 }
                try fileHandle.handle.seek(toOffset: UInt64(max(0, position)))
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
        if let position = try? fileHandle.handle.offset(), let size = try? fileHandle.handle.seekToEnd() {
            try? fileHandle.handle.seek(toOffset: position)
            return Int64(exactly: size) ?? 0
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
        guard sandbox.allowNetwork else { return "" }
        // A script may inspect only the value it set itself for its own account URL.
        return (urlHeaderOverrides[accountURL] ?? [:]).first { $0.key.caseInsensitiveCompare("Cookie") == .orderedSame }?.value ?? ""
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
        guard let url = try? LiveURLPolicy.validatedURL(urlString), !LoopbackAudioRelay.isPrivateHost(url.host) else {
            log(.error, "HostUrlGetString invalid url: " + urlString)
            return .empty
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpShouldHandleCookies = false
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

        if noCookie { request.setValue(nil, forHTTPHeaderField: "Cookie") }
        let configuration = BoundedHTTPTransfer.hardenedConfiguration(timeout: 20)
        let transfer = BoundedHTTPTransfer(configuration: configuration, maximumBytes: 16 * 1024 * 1024, redirects: .refuse)
        let response = ScriptHTTPCompletion()
        let outgoing = request
        let task = Task.detached {
            do {
                let answer = try await transfer.run(outgoing)
                let lines = ["HTTP/1.1 " + String(answer.http.statusCode)] + answer.http.allHeaderFields.map { "\($0.key): \($0.value)" }
                response.finish(ScriptHTTPResult(status: answer.http.statusCode, content: ClassicText.decodeText(data: answer.data),
                                                 header: lines.joined(separator: "\r\n")))
            } catch { response.finish(.empty) }
        }
        guard response.ready.wait(timeout: .now() + 25) == .success else { task.cancel(); return .empty }
        return response.result()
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


private final class ScriptHTTPCompletion: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var value = ScriptHTTPResult.empty
    func finish(_ result: ScriptHTTPResult) {
        lock.lock(); value = result; lock.unlock(); ready.signal()
    }
    func result() -> ScriptHTTPResult { lock.lock(); defer { lock.unlock() }; return value }
}
