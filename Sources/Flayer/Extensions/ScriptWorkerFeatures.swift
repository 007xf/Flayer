import Foundation
import JavaScriptCore

/// Typed bridges from ScriptWorker to the high-level extension APIs.
/// All calls run on the worker's own queue; results are plain Swift values so the
/// host can return them across concurrency domains.
extension ScriptWorker {
    // MARK: Media play parse

    func playItemParse(path: String) -> PlayItemResult? {
        onQueue {
            guard hasFunctionOnQueue("PlayitemParse") else { return nil }
            let metadata = JSValue(newObjectIn: context)!
            let qualities = JSValue(newArrayIn: context)!
            deadline = .now() + 10
            context.exception = nil
            let function = context.objectForKeyedSubscript("PlayitemParse")
            _ = function?.call(withArguments: [path, metadata, qualities])
            deadline = .distantFuture
            if let exception = context.exception {
                context.exception = nil
                log(.error, "PlayitemParse exception: " + (exception.toString() ?? "?"))
                return nil
            }
            var result = PlayItemResult()
            result.metadata = makePlayItemMetadata(from: metadata)
            if let qualityArray = qualities.toArray() as? [Any] {
                for item in qualityArray {
                    let dictionary = item as? [String: Any] ?? [:]
                    let url = ScriptWorker.stringValue(dictionary["url"] ?? "")
                    if url.isEmpty { continue }
                    let title = ScriptWorker.stringValue(dictionary["title"] ?? "")
                    var extra: [String: String] = [:]
                    for (key, value) in dictionary where key != "url" && key != "title" {
                        extra[key] = ScriptWorker.stringValue(value)
                    }
                    result.qualities.append(PlayItemQuality(title: title, url: url, extra: extra))
                }
            }
            return result
        }
    }

    func playItemCheck(path: String) -> Bool {
        callBool("PlayitemCheck", [path]) ?? false
    }

    private func makePlayItemMetadata(from value: JSValue) -> PlayItemMetadata {
        var metadata = PlayItemMetadata()
        guard let dictionary = value.toDictionary() as? [String: Any] else { return metadata }
        var raw: [String: String] = [:]
        for (key, item) in dictionary { raw[key] = ScriptWorker.stringValue(item) }
        metadata.raw = raw
        metadata.vid = raw["vid"] ?? ""
        metadata.webURL = raw["webUrl"] ?? raw["webURL"] ?? ""
        metadata.title = ClassicText.resolve(raw["title"] ?? "")
        metadata.author = raw["author"] ?? ""
        metadata.content = raw["content"] ?? ""
        metadata.date = raw["date"] ?? ""
        metadata.fileExtension = raw["fileExt"] ?? ""
        metadata.thumbnail = raw["thumbnail"] ?? ""
        metadata.viewCount = raw["viewCount"] ?? ""
        metadata.likeCount = raw["likeCount"] ?? ""
        metadata.dislikeCount = raw["dislikeCount"] ?? ""
        metadata.errorMessage = ClassicText.resolve(raw["errorMessage"] ?? "")
        metadata.durationMilliseconds = Int64(raw["duration"] ?? "") ?? 0
        metadata.seekSeconds = Double(raw["seek"] ?? "") ?? 0
        metadata.type3D = Int(raw["type3D"] ?? "") ?? 0
        metadata.is360 = (raw["is360"] ?? "0") != "0"
        metadata.is180 = (raw["is180"] ?? "0") != "0"
        metadata.chatURL = raw["chatUrl"] ?? ""
        metadata.chatScript = raw["chatScript"] ?? ""
        if let subtitles = dictionary["subtitle"] as? [Any] {
            for item in subtitles {
                let subtitleDictionary = item as? [String: Any] ?? [:]
                var subtitle = PlayItemSubtitle()
                subtitle.name = ClassicText.resolve(ScriptWorker.stringValue(subtitleDictionary["name"] ?? ""))
                subtitle.languageTranslated = ScriptWorker.stringValue(subtitleDictionary["langTranslated"] ?? "")
                subtitle.languageOriginal = ScriptWorker.stringValue(subtitleDictionary["langOriginal"] ?? "")
                subtitle.languageCode = ScriptWorker.stringValue(subtitleDictionary["langCode"] ?? "")
                subtitle.kind = ScriptWorker.stringValue(subtitleDictionary["kind"] ?? "")
                subtitle.url = ScriptWorker.stringValue(subtitleDictionary["url"] ?? "")
                subtitle.fileContent = ScriptWorker.stringValue(subtitleDictionary["fileContent"] ?? "")
                metadata.subtitles.append(subtitle)
            }
        }
        if let chapters = dictionary["chapter"] as? [Any] {
            for item in chapters {
                let chapterDictionary = item as? [String: Any] ?? [:]
                var chapter = PlayItemChapter()
                chapter.title = ClassicText.resolve(ScriptWorker.stringValue(chapterDictionary["title"] ?? ""))
                if let time = chapterDictionary["time"] {
                    chapter.timeMilliseconds = Int64(ScriptWorker.stringValue(time)) ?? 0
                } else if let seconds = chapterDictionary["time_second"] {
                    chapter.timeMilliseconds = Int64((Double(ScriptWorker.stringValue(seconds)) ?? 0) * 1000)
                }
                metadata.chapters.append(chapter)
            }
        }
        return metadata
    }

    // MARK: Playlist parse

    func playlistParse(path: String) -> [MediaSource]? {
        onQueue {
            guard hasFunctionOnQueue("PlaylistParse") else { return nil }
            deadline = .now() + 10
            context.exception = nil
            let function = context.objectForKeyedSubscript("PlaylistParse")
            let value = function?.call(withArguments: [path])
            deadline = .distantFuture
            if let exception = context.exception {
                context.exception = nil
                log(.error, "PlaylistParse exception: " + (exception.toString() ?? "?"))
                return nil
            }
            guard let value, let array = value.toArray() as? [Any] else { return nil }
            var sources: [MediaSource] = []
            for item in array {
                let dictionary = item as? [String: Any] ?? [:]
                let urlText = ScriptWorker.stringValue(dictionary["url"] ?? dictionary["webUrl"] ?? "")
                guard let url = URL(string: urlText), url.scheme != nil else { continue }
                var source = MediaSource(url: url, kind: .url)
                let title = ClassicText.resolve(ScriptWorker.stringValue(dictionary["title"] ?? dictionary["name"] ?? ""))
                if !title.isEmpty { source.title = title }
                sources.append(source)
            }
            return sources
        }
    }

    // MARK: URL list

    func urlCategories() -> [[String: String]]? {
        callDictionaryArray("GetCategorys", timeout: 8)
    }

    func urlSorts(category: String, extra: String, pathToken: String, query: String) -> String? {
        callString("GetSorts", [category, extra, pathToken, query], timeout: 8)
    }

    func urlList(category: String, extra: String, pathToken: String, query: String, pageToken: String) -> [[String: String]]? {
        callDictionaryArray("GetUrlList", [category, extra, pathToken, query, pageToken], timeout: 15)
    }

    // MARK: Subtitle translate / search

    func translate(text: String, from: String, to: String) -> String? {
        guard hasFunctionOnQueue("Translate") else { return nil }
        let result = callString("Translate", [text, from, to], timeout: 20)
        return result
    }

    func sourceLanguages() -> [String] {
        callStringArray("GetSrcLangs", timeout: 5) ?? []
    }

    func targetLanguages() -> [String] {
        callStringArray("GetDstLangs", timeout: 5) ?? []
    }

    func subtitleSearch(fileName: String, metadata: [String: String]) -> [ScriptSubtitleCandidate] {
        onQueue {
            guard hasFunctionOnQueue("SubtitleSearch") else { return [] }
            let metadataObject = JSValue(newObjectIn: context)!
            for (key, value) in metadata {
                metadataObject.setObject(value, forKeyedSubscript: key as NSString)
            }
            deadline = .now() + 20
            context.exception = nil
            let function = context.objectForKeyedSubscript("SubtitleSearch")
            let value = function?.call(withArguments: [fileName, metadataObject])
            deadline = .distantFuture
            if let exception = context.exception {
                context.exception = nil
                log(.error, "SubtitleSearch exception: " + (exception.toString() ?? "?"))
                return []
            }
            guard let value, let array = value.toArray() as? [Any] else { return [] }
            var results: [ScriptSubtitleCandidate] = []
            for (index, item) in array.enumerated() {
                let dictionary = item as? [String: Any] ?? [:]
                var identifier = ScriptWorker.stringValue(dictionary["id"] ?? "")
                if identifier.isEmpty { identifier = String(index) }
                var candidate = ScriptSubtitleCandidate(id: identifier)
                candidate.title = ClassicText.resolve(ScriptWorker.stringValue(dictionary["title"] ?? dictionary["name"] ?? ""))
                candidate.language = ScriptWorker.stringValue(dictionary["language"] ?? dictionary["lang"] ?? "")
                candidate.format = ScriptWorker.stringValue(dictionary["format"] ?? "")
                candidate.url = ScriptWorker.stringValue(dictionary["url"] ?? "")
                candidate.downloads = Int(ScriptWorker.stringValue(dictionary["download"] ?? dictionary["downloads"] ?? "")) ?? 0
                candidate.rating = Double(ScriptWorker.stringValue(dictionary["rating"] ?? "")) ?? 0
                candidate.author = ScriptWorker.stringValue(dictionary["author"] ?? "")
                for (key, value) in dictionary {
                    candidate.extra[key] = ScriptWorker.stringValue(value)
                }
                results.append(candidate)
            }
            return results
        }
    }

    func subtitleDownload(id: String) -> String? {
        callString("SubtitleDownload", [id], timeout: 25)
    }

    func subtitleLanguages() -> [String] {
        guard let raw = callString("GetLanguages", timeout: 5) else { return [] }
        return raw.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "|" })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: Web account / broadcast

    func broadcastListScript() -> String? {
        callString("GetBroadcastListScript", timeout: 3)
    }

    func broadcastListURL() -> String? {
        callString("GetBroadcastListUrl", timeout: 3)
    }

    func webAccountURL() -> String? {
        callString("GetWebAccountUrl", timeout: 3)
    }

    func webAccountDomain() -> String? {
        callString("GetWebAccountDomain", timeout: 3)
    }

    func loginTitle() -> String? {
        callString("GetLoginTitle", timeout: 3)
    }

    func hasLogin() -> Bool {
        hasFunction("ServerLogin") || hasFunction("GetWebAccountUrl")
    }
}
