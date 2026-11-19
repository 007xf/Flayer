import Foundation
import JavaScriptCore

/// Sandbox policy for an extension runtime (from ExtensionSettings).
public struct ScriptSandbox: Sendable {
    public var allowNetwork: Bool
    public var allowFileSystem: Bool

    public init(allowNetwork: Bool = false, allowFileSystem: Bool = false) {
        self.allowNetwork = allowNetwork
        self.allowFileSystem = allowFileSystem
    }
}

/// Player actions an extension can request through the Host* player functions.
public enum ScriptPlayerAction: Sendable {
    case play
    case pause
    case togglePlay
    case stop
    case seek(Double)
    case command(String)
    case setSubtitle(String)
    case notify(String, Int)
}

/// One JavaScriptCore runtime dedicated to a single extension script.
///
/// All JS execution is serialized on a private queue. Host* functions enforce
/// the per-call deadline (extension timeout protection); pure-JS infinite loops
/// cannot be preempted by public JavaScriptCore API, which is documented as a
/// known limitation. HostIncTimeOut extends the deadline like classic players do.
final class ScriptWorker {
    // MARK: State

    let info: ScriptExtensionInfo
    let extensionRoot: URL
    let configFolder: URL
    let scriptFolder: URL
    let sandbox: ScriptSandbox

    let queue: DispatchQueue
    let queueKey = DispatchSpecificKey<UInt8>()
    let context: JSContext
    private(set) var timedOut = false
    private(set) var exceptionMessage: String?
    var deadline: DispatchTime = .distantFuture
    private let startTime = DispatchTime.now()
    private var threadCounter = 0

    // Data storage (ScriptWorkerIO.swift)
    var fileHandles: [UInt: ScriptFileHandle] = [:]
    var httpHandles: [UInt: ScriptHTTPResult] = [:]
    var nextHandle: UInt = 1
    var stringStorage: [String: String] = [:]
    var integerStorage: [String: Int] = [:]
    var urlHeaderOverrides: [String: [String: String]] = [:]
    var storageLoaded = false
    /// Web account metadata filled in by ScriptExtensionHost after loading.
    var accountURL: String = ""
    var accountDomain: String = ""
    var broadcastScriptURL: String = ""

    // Callbacks installed by ScriptExtensionHost.
    var consoleHandler: ((ExtensionConsoleLevel, String) -> Void)?
    var snapshotProvider: (() -> ScriptPlayerSnapshot)?
    var actionHandler: ((ScriptPlayerAction) -> Void)?

    var snapshot: ScriptPlayerSnapshot { snapshotProvider?() ?? ScriptPlayerSnapshot() }
    var tickCount: UInt32 { UInt32(truncatingIfNeeded: (DispatchTime.now().uptimeNanoseconds - startTime.uptimeNanoseconds) / 1_000_000) }
    var executionFolder: URL { Bundle.main.bundleURL.deletingLastPathComponent() }

    // MARK: Init

    init(info: ScriptExtensionInfo,
         extensionRoot: URL,
         configFolder: URL,
         scriptFolder: URL,
         sandbox: ScriptSandbox) {
        self.info = info
        self.extensionRoot = extensionRoot
        self.configFolder = configFolder
        self.scriptFolder = scriptFolder
        self.sandbox = sandbox
        self.queue = DispatchQueue(label: "app.flayer.extension." + info.id.replacingOccurrences(of: "/", with: "."))
        self.queue.setSpecific(key: queueKey, value: 1)
        self.context = JSContext()!
        self.context.name = info.name
        self.context.exceptionHandler = { [weak self] _, exception in
            guard let self, let exception else { return }
            let message = exception.toString() ?? "unknown JavaScript exception"
            self.exceptionMessage = message
            self.log(.error, message)
        }
    }

    // MARK: Queue helpers

    private var isOnQueue: Bool { DispatchQueue.getSpecific(key: queueKey) != nil }

    func onQueue<T>(_ body: () throws -> T) rethrows -> T {
        if isOnQueue { return try body() }
        return try queue.sync(execute: body)
    }

    func async(_ body: @escaping () -> Void) {
        queue.async(execute: body)
    }

    // MARK: Lifecycle

    /// Installs the compatibility prelude, the Host* API and evaluates the script.
    func load() throws {
        try onQueue {
            try loadStorage()
            installPrelude()
            ScriptHostAPI.install(into: self)
            try evaluateScript()
            if hasFunction("OnInitialize") {
                _ = call("OnInitialize")
            }
            if let languages = callStringArray("GetLanguages"), !languages.isEmpty {
                _ = languages
            }
        }
    }

    func unload() {
        onQueue {
            if hasFunction("OnFinalize") { _ = call("OnFinalize") }
            for (_, handle) in fileHandles { handle.close() }
            fileHandles.removeAll()
            httpHandles.removeAll()
            saveStorage()
        }
    }

    private func installPrelude() {
        context.evaluateScript(ScriptWorker.prelude)
        if let exception = context.exception {
            log(.error, "prelude error: " + (exception.toString() ?? "?"))
            context.exception = nil
        }
    }

    private func evaluateScript() throws {
        guard info.format == .javaScript else {
            throw ScriptExtensionError.unsupportedFormat(info.format.rawValue)
        }
        guard let data = try? Data(contentsOf: info.scriptURL) else {
            throw ScriptExtensionError.scriptNotFound(info.scriptURL)
        }
        let source = ClassicText.decodeText(data: data)
        context.exception = nil
        _ = context.evaluateScript(source, withSourceURL: info.scriptURL)
        if let exception = context.exception {
            let message = exception.toString() ?? "unknown compile error"
            context.exception = nil
            throw ScriptExtensionError.compileFailed(message)
        }
    }

    func hasFunction(_ name: String) -> Bool {
        onQueue {
            let value = context.objectForKeyedSubscript(name)
            return value != nil && !(value?.isUndefined ?? true) && (value?.isObject ?? false)
        }
    }

    // MARK: Calling into JS

    /// Calls a global JS function, returns its JSValue result (nil on error or timeout).
    @discardableResult
    func call(_ name: String, _ arguments: [Any] = [], timeout: TimeInterval = 5) -> JSValue? {
        onQueue {
            guard !timedOut else { return nil }
            guard let function = context.objectForKeyedSubscript(name), !function.isUndefined, function.isObject else {
                return nil
            }
            deadline = .now() + timeout
            context.exception = nil
            let result = function.call(withArguments: arguments)
            deadline = .distantFuture
            if let exception = context.exception {
                context.exception = nil
                let message = exception.toString() ?? "unknown exception"
                exceptionMessage = message
                log(.error, "exception in " + name + ": " + message)
                return nil
            }
            return result
        }
    }

    func callString(_ name: String, _ arguments: [Any] = [], timeout: TimeInterval = 3) -> String? {
        guard let value = call(name, arguments, timeout: timeout), !value.isUndefined, !value.isNull else { return nil }
        if let string = value.toString(), string != "undefined", string != "null" { return string }
        return nil
    }

    func callNumber(_ name: String, _ arguments: [Any] = [], timeout: TimeInterval = 3) -> Double? {
        guard let value = call(name, arguments, timeout: timeout), !value.isUndefined, !value.isNull else { return nil }
        let number = value.toDouble()
        return number.isFinite ? number : nil
    }

    func callBool(_ name: String, _ arguments: [Any] = [], timeout: TimeInterval = 3) -> Bool? {
        guard let value = call(name, arguments, timeout: timeout), !value.isUndefined, !value.isNull else { return nil }
        return value.toBool()
    }

    /// Calls a function returning an array of values, converted to strings.
    func callStringArray(_ name: String, _ arguments: [Any] = [], timeout: TimeInterval = 3) -> [String]? {
        guard let value = call(name, arguments, timeout: timeout), !value.isUndefined, !value.isNull else { return nil }
        if let array = value.toArray() as? [Any] {
            return array.map { item in
                if let string = item as? String { return ClassicText.resolve(string) }
                return String(describing: item)
            }
        }
        if let single = value.toString() { return [single] }
        return nil
    }

    /// Calls a function returning array<dictionary> and flattens values to strings.
    func callDictionaryArray(_ name: String, _ arguments: [Any] = [], timeout: TimeInterval = 5) -> [[String: String]]? {
        guard let value = call(name, arguments, timeout: timeout), !value.isUndefined, !value.isNull else { return nil }
        guard let array = value.toArray() as? [Any] else { return nil }
        return array.compactMap { item -> [String: String]? in
            if let dictionary = item as? [String: Any] {
                var result: [String: String] = [:]
                for (key, raw) in dictionary {
                    result[key] = ScriptWorker.stringValue(raw)
                }
                return result
            }
            if let jsValue = item as? JSValue, let dictionary = jsValue.toDictionary() as? [String: Any] {
                var result: [String: String] = [:]
                for (key, raw) in dictionary { result[key] = ScriptWorker.stringValue(raw) }
                return result
            }
            return nil
        }
    }

    // MARK: Events

    /// Dispatches a lifecycle event; returns true when the script handled it.
    @discardableResult
    func dispatchEvent(_ event: String, arguments: [String]) -> Bool {
        onQueue {
            guard !timedOut, hasFunctionOnQueue(event) else { return false }
            deadline = .now() + 5
            context.exception = nil
            timingEventStart = DispatchTime.now()
            let function = context.objectForKeyedSubscript(event)
            var callArguments: [Any] = []
            for (index, argument) in arguments.enumerated() {
                if index == 1 || index == 2, let number = Double(argument), event == "OnSeek" || event == "OnCommand" {
                    callArguments.append(number)
                } else {
                    callArguments.append(argument)
                }
            }
            _ = function?.call(withArguments: callArguments)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - timingEventStart.uptimeNanoseconds) / 1_000_000
            if elapsed > 5000 {
                log(.warning, "event " + event + " took " + String(format: "%.0f", elapsed) + " ms (timeout protection is cooperative)")
            }
            timingEventStart = .now()
            deadline = .distantFuture
            if let exception = context.exception {
                context.exception = nil
                let message = exception.toString() ?? "unknown exception"
                exceptionMessage = message
                log(.error, "exception in " + event + ": " + message)
            }
            return true
        }
    }

    private var timingEventStart: DispatchTime = .now()

    func hasFunctionOnQueue(_ name: String) -> Bool {
        let value = context.objectForKeyedSubscript(name)
        return value != nil && !(value?.isUndefined ?? true) && (value?.isObject ?? false)
    }

    // MARK: Timeout / logging

    /// True when the current Host call exceeded the script deadline. Sets a JS
    /// exception so the running script aborts at the next Host API call.
    func checkTimeout() -> Bool {
        if timedOut { return true }
        if deadline != .distantFuture, DispatchTime.now() > deadline {
            timedOut = true
            context.exception = JSValue(newErrorFromMessage: "Extension timed out", in: context)
            log(.error, "timeout: script exceeded its time budget (script aborted at next Host call)")
            return true
        }
        return false
    }

    func extendTimeout(milliseconds: Int) {
        guard deadline != .distantFuture else { return }
        deadline = deadline + .milliseconds(max(0, milliseconds))
    }

    func sleep(milliseconds: Int) -> Bool {
        var remaining = max(0, milliseconds)
        while remaining > 0 {
            if checkTimeout() { return false }
            let slice = min(remaining, 50)
            Thread.sleep(forTimeInterval: Double(slice) / 1000)
            remaining -= slice
        }
        return true
    }

    func log(_ level: ExtensionConsoleLevel, _ message: String) {
        consoleHandler?(level, message)
    }

    func createThread(_ callback: JSValue?, parameter: JSValue?) -> Int {
        threadCounter += 1
        let threadID = threadCounter
        if let callback, callback.isObject {
            // JavaScriptCore has a single context per worker: execute inline to keep
            // the context thread-confined (documented divergence from AngelScript).
            _ = callback.call(withArguments: parameter.map { [$0] } ?? [])
        }
        return threadID
    }

    func waitThread(_ threadID: Int) -> Bool {
        _ = threadID
        return true
    }

    func messageBox(content: String, title: String, icon: Int) -> Int {
        log(.info, "message box[" + String(icon) + "]: " + title + " - " + content)
        return 0
    }

    func action(_ action: ScriptPlayerAction) {
        actionHandler?(action)
    }

    static func stringValue(_ value: Any) -> String {
        switch value {
        case let string as String: return ClassicText.resolve(string)
        case let number as NSNumber: return number.stringValue
        case let value as JSValue: return value.toString() ?? ""
        default: return String(describing: value)
        }
    }

    func jsString(_ value: JSValue?) -> String {
        guard let value, !value.isUndefined, !value.isNull else { return "" }
        return value.toString() ?? ""
    }

    func jsInt(_ value: JSValue?) -> Int {
        guard let value, !value.isUndefined, !value.isNull else { return 0 }
        return Int(value.toInt32())
    }

    func jsBool(_ value: JSValue?) -> Bool {
        guard let value, !value.isUndefined, !value.isNull else { return false }
        return value.toBool()
    }

    func object() -> JSValue { JSValue(newObjectIn: context)! }
    func array() -> JSValue { JSValue(newArrayIn: context)! }
    var jsContext: JSContext { context }

    // MARK: Compatibility prelude

    /// JavaScript shims for the AngelScript helpers classic scripts rely on.
    /// Ported extensions can use JsonReader/JsonValue, IniFile, FileIO and the
    /// Mutex/Event stubs without importing anything.
    static let prelude = """
    function print(message) { HostPrintUTF8(String(message)); }
    function HostPrint(message) { HostPrintUTF8(String(message)); }
    function formatInt(value) { return String(Math.trunc(Number(value) || 0)); }
    function formatFloat(value) { return String(Number(value) || 0); }
    function formatFloat2(value, digits) { return (Number(value) || 0).toFixed(digits === undefined ? 2 : digits); }
    function HostFormatInt(value) { return formatInt(value); }

    function JsonValue(value) { this._value = value; }
    JsonValue.prototype.isNull = function() { return this._value === null || this._value === undefined; };
    JsonValue.prototype.isBool = function() { return typeof this._value === "boolean"; };
    JsonValue.prototype.isInt = function() { return typeof this._value === "number" && Math.floor(this._value) === this._value; };
    JsonValue.prototype.isUInt = function() { return this.isInt() && this._value >= 0; };
    JsonValue.prototype.isInt64 = JsonValue.prototype.isInt;
    JsonValue.prototype.isUInt64 = JsonValue.prototype.isUInt;
    JsonValue.prototype.isFloat = function() { return typeof this._value === "number"; };
    JsonValue.prototype.isDouble = JsonValue.prototype.isFloat;
    JsonValue.prototype.isNumeric = JsonValue.prototype.isFloat;
    JsonValue.prototype.isIntegral = JsonValue.prototype.isInt;
    JsonValue.prototype.isString = function() { return typeof this._value === "string"; };
    JsonValue.prototype.isArray = function() { return Array.isArray(this._value); };
    JsonValue.prototype.isObject = function() { return this._value !== null && typeof this._value === "object" && !Array.isArray(this._value); };
    JsonValue.prototype.canString = function() { return this._value !== null && this._value !== undefined; };
    JsonValue.prototype.asInt = function() { return parseInt(this._value, 10) || 0; };
    JsonValue.prototype.asUInt = function() { return Math.max(0, parseInt(this._value, 10) || 0); };
    JsonValue.prototype.asInt64 = JsonValue.prototype.asInt;
    JsonValue.prototype.asUInt64 = JsonValue.prototype.asUInt;
    JsonValue.prototype.asFloat = function() { return parseFloat(this._value) || 0; };
    JsonValue.prototype.asDouble = JsonValue.prototype.asFloat;
    JsonValue.prototype.asBool = function() { return !!this._value; };
    JsonValue.prototype.asString = function() { return this._value === null || this._value === undefined ? "" : String(this._value); };
    JsonValue.prototype.size = function() { return this._value && typeof this._value === "object" ? Object.keys(this._value).length : 0; };
    JsonValue.prototype.getKeys = function() { return this._value && typeof this._value === "object" ? Object.keys(this._value) : []; };
    JsonValue.prototype.get = function(key) { return new JsonValue(this._value === null || this._value === undefined ? undefined : this._value[key]); };
    JsonValue.prototype.at = function(index) { return this.get(index); };

    function JsonReader() {}
    JsonReader.prototype.parse = function(text, root) {
        try { root._value = JSON.parse(String(text)); return true; } catch (error) { return false; }
    };

    function IniFile() { this._sections = {}; this._sectionOrder = []; }
    IniFile.prototype.Open = function(path) {
        var fp = HostFileOpen(path);
        if (!fp) { return false; }
        var length = HostFileLength(fp);
        var text = HostFileRead(fp, length);
        HostFileClose(fp);
        return this.OpenString(text);
    };
    IniFile.prototype.OpenString = function(text) {
        this._sections = {}; this._sectionOrder = [];
        var current = "";
        var lines = String(text).split(/\\r?\\n/);
        for (var i = 0; i < lines.length; i++) {
            var line = lines[i].replace(/^\\s+|\\s+$/g, "");
            if (line.length === 0 || line.charAt(0) === ";" || line.charAt(0) === "#") { continue; }
            if (line.charAt(0) === "[" && line.charAt(line.length - 1) === "]") {
                current = line.substring(1, line.length - 1);
                if (!this._sections[current]) { this._sections[current] = {}; this._sectionOrder.push(current); }
                continue;
            }
            var eq = line.indexOf("=");
            if (eq > 0 && current.length > 0) {
                if (!this._sections[current]) { this._sections[current] = {}; this._sectionOrder.push(current); }
                this._sections[current][line.substring(0, eq).replace(/^\\s+|\\s+$/g, "")] = line.substring(eq + 1).replace(/^\\s+|\\s+$/g, "");
            }
        }
        return true;
    };
    IniFile.prototype.Save = function(path) {
        var lines = [];
        for (var s = 0; s < this._sectionOrder.length; s++) {
            var section = this._sectionOrder[s];
            lines.push("[" + section + "]");
            var items = this._sections[section] || {};
            for (var key in items) { lines.push(key + "=" + items[key]); }
            lines.push("");
        }
        var fp = HostFileCreate(path);
        if (!fp) { return false; }
        HostFileWrite(fp, lines.join("\\r\\n"));
        HostFileClose(fp);
        return true;
    };
    IniFile.prototype.IsEmpty = function() { return this._sectionOrder.length === 0; };
    IniFile.prototype.Clear = function() { this._sections = {}; this._sectionOrder = []; };
    IniFile.prototype.GetProfileString = function(section, key, defaultValue) {
        var item = this._sections[section];
        if (item && item[key] !== undefined) { return item[key]; }
        return defaultValue === undefined ? "" : defaultValue;
    };
    IniFile.prototype.GetProfileInt = function(section, key, defaultValue) {
        var value = parseInt(this.GetProfileString(section, key, ""), 10);
        return isNaN(value) ? (defaultValue === undefined ? 0 : defaultValue) : value;
    };
    IniFile.prototype.WriteProfileString = function(section, key, value) {
        if (!this._sections[section]) { this._sections[section] = {}; this._sectionOrder.push(section); }
        this._sections[section][key] = String(value);
        return true;
    };
    IniFile.prototype.WriteProfileInt = function(section, key, value) { return this.WriteProfileString(section, key, formatInt(value)); };

    function FileIO() { this._fp = 0; }
    FileIO.prototype.Open = function(path, forWrite) { this._fp = forWrite ? HostFileCreate(path) : HostFileOpen(path); return this._fp !== 0; };
    FileIO.prototype.Close = function() { if (this._fp) { HostFileClose(this._fp); this._fp = 0; } };
    FileIO.prototype.Seek = function(offset, from) { return HostFileSeek(this._fp, offset, from); };
    FileIO.prototype.GetLength = function() { return HostFileLength(this._fp); };
    FileIO.prototype.SetLength = function(length) { return HostFileSetLength(this._fp, length); };
    FileIO.prototype.ReadBYTE = function() { return HostFileReadBYTE(this._fp); };
    FileIO.prototype.ReadWORD = function() { return HostFileReadWORD(this._fp); };
    FileIO.prototype.ReadDWORD = function() { return HostFileReadDWORD(this._fp); };
    FileIO.prototype.ReadQWORD = function() { return HostFileReadQWORD(this._fp); };
    FileIO.prototype.Read = function(length) { return HostFileRead(this._fp, length); };
    FileIO.prototype.WriteBYTE = function(data) { return HostFileWriteBYTE(this._fp, data); };
    FileIO.prototype.WriteWORD = function(data) { return HostFileWriteWORD(this._fp, data); };
    FileIO.prototype.WriteDWORD = function(data) { return HostFileWriteDWORD(this._fp, data); };
    FileIO.prototype.WriteQWORD = function(data) { return HostFileWriteQWORD(this._fp, data); };
    FileIO.prototype.Write = function(data) { return HostFileWrite(this._fp, data); };

    function Mutex() { this._locked = false; }
    Mutex.prototype.Lock = function() { this._locked = true; };
    Mutex.prototype.Unlock = function() { this._locked = false; };
    Mutex.prototype.TryLock = function() { if (this._locked) { return false; } this._locked = true; return true; };
    function LockGuard(mutex) { this._mutex = mutex; if (mutex) { mutex.Lock(); } }
    function UniqueLock(mutex) { this._mutex = mutex; }
    UniqueLock.prototype.Lock = function() { if (this._mutex) { this._mutex.Lock(); } };
    UniqueLock.prototype.Unlock = function() { if (this._mutex) { this._mutex.Unlock(); } };
    UniqueLock.prototype.TryLock = function() { return this._mutex ? this._mutex.TryLock() : false; };
    function CondVar() {}
    CondVar.prototype.WaitFor = function(uniqueLock, milliseconds) { HostSleep(milliseconds); return true; };
    CondVar.prototype.NotifyOne = function() {};
    CondVar.prototype.NotifyAll = function() {};
    function Event(manualReset) { this._manual = !!manualReset; this._set = false; }
    Event.prototype.Set = function() { this._set = true; };
    Event.prototype.Reset = function() { this._set = false; };
    Event.prototype.Wait = function(milliseconds) { HostSleep(milliseconds); return this._set; };
    Event.prototype.Check = function() { return this._set; };
    """
}
