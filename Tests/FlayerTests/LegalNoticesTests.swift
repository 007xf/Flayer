import AppKit
import Foundation
import Testing
@testable import Flayer

/// The licence statement, the third-party notices, the acknowledgements and the places the app shows them.
@Suite("Licence notices")
@MainActor
struct LegalNoticesTests {
    private nonisolated static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func text(_ relative: String) throws -> String {
        try String(contentsOf: Self.root.appendingPathComponent(relative), encoding: .utf8)
    }

    @Test func helpMenuListsAcknowledgementsAndOpenSourceLicences() throws {
        let help = try #require(FlayerMenuBuilder(session: nil).mainMenu(registeringIn: nil).items.last?.submenu)
        let titles = help.items.map(\.title)
        #expect(titles.contains(FL("致谢")) && titles.contains(FL("开源许可")))
        FlayerL10n.$override.withValue(.en) {
            #expect(FL("致谢") == "Acknowledgements" && FL("开源许可") == "Open-Source Licences")
        }
        let opened = help.items.compactMap { $0.representedObject as? String }
        #expect(Set(opened) == Set(FlayerLegalDocuments.Kind.allCases.map(\.fileName)))
        #expect(opened.sorted() == ["ACKNOWLEDGEMENTS.md", "THIRD_PARTY_NOTICES.md"])
    }

    @Test func aboutMenuEntryHasATargetThatDoesNotNeedASession() throws {
        let builder = FlayerMenuBuilder(session: nil)
        let appMenu = try #require(builder.mainMenu(registeringIn: nil).items.first?.submenu)
        let about = try #require(appMenu.items.first)
        #expect(about.title == FL("关于 Flayer") && about.target === builder && about.action != nil)
    }

    @Test func bundledDocumentsArePresentAndEqualTheRepositoryRootFiles() throws {
        for kind in FlayerLegalDocuments.Kind.allCases {
            let bundled = try #require(FlayerLegalDocuments.bundledURL(for: kind), "\(kind.fileName) is missing from the resource bundle")
            let bundledText = try String(contentsOf: bundled, encoding: .utf8)
            #expect(bundledText.count > 1000)
            #expect(bundledText == (try text(kind.fileName)),
                    "\(kind.fileName): run `python3 scripts/generate-third-party-notices.py` to refresh the resource copy")
        }
        let danmaku = FlayerResources.bundle.url(forResource: "Resources", withExtension: nil)?
            .appendingPathComponent("Notices/LiveDanmakuSources.txt")
        #expect(danmaku.map { FileManager.default.fileExists(atPath: $0.path) } == true)
    }

    @Test func theLicenceTextIsBundledAndEqualsTheRepositoryLicence() throws {
        let bundled = try #require(FlayerLegalDocuments.bundledLicenseURL(), "the licence text is missing from the resource bundle")
        #expect(try String(contentsOf: bundled, encoding: .utf8) == (try text("LICENSE")),
                "run `python3 scripts/generate-third-party-notices.py` to refresh the resource copy")
        // The web address stays only as the source link.
        #expect(FlayerLegalDocuments.licenseURL.absoluteString.hasPrefix(FlayerLegalDocuments.repositoryURL.absoluteString))
    }

    @Test func aboutSetsEachSentenceOnItsOwnLineWithTheWordsUnchanged() {
        let copyright = FlayerAboutView.copyrightLines()
        #expect(copyright == ["Copyright © 2026 Flayer contributors.", "Licensed under the GNU General Public License, version 3 or later."])
        #expect(copyright.joined(separator: " ") == AppInfo.copyright)
        for language in FlayerL10n.Language.allCases {
            FlayerL10n.$override.withValue(language) {
                let lines = FlayerAboutPanel.noticeLines().map { String($0.characters) }
                #expect(lines.count == 3, "\(lines)")
                #expect(lines.joined().replacingOccurrences(of: " ", with: "") == String(FlayerAboutPanel.noticeText().characters).replacingOccurrences(of: " ", with: ""))
                #expect(lines.last?.contains(FlayerLegalDocuments.repositoryURL.absoluteString) == true)
            }
        }
    }

    @Test func repositoryFallbackAddressesPointAtTheRootDocuments() {
        #expect(FlayerLegalDocuments.repositoryDocumentURL(for: .thirdPartyNotices).absoluteString
                == "https://github.com/007xf/Flayer/blob/main/THIRD_PARTY_NOTICES.md")
        #expect(FlayerLegalDocuments.repositoryDocumentURL(for: .acknowledgements).absoluteString
                == "https://github.com/007xf/Flayer/blob/main/ACKNOWLEDGEMENTS.md")
        #expect(FlayerLegalDocuments.repositoryURL.absoluteString == FlayerShortcutsDocument.url.absoluteString
            .replacingOccurrences(of: "/blob/main/docs/KEYBOARD_SHORTCUTS.md", with: ""))
    }

    @Test func everyShippedCatalogShaderIsListedInTheNotices() throws {
        let notices = try text("THIRD_PARTY_NOTICES.md")
        let shipped = MPVShaderLibrary.entries.filter { $0.kind != "local-metal-port" }
        #expect(shipped.count >= 37, "the public edition lists 20 effects and 17 other shaders")
        for entry in shipped {
            #expect(notices.contains("`\(entry.id)`"), "\(entry.id) is in the shader catalog but not in THIRD_PARTY_NOTICES.md")
            if let commit = entry.upstreamCommit ?? entry.commit {
                #expect(notices.contains(commit), "\(entry.id): pinned revision \(commit) is not in THIRD_PARTY_NOTICES.md")
            }
        }
    }

    @Test func theNoticesNameLibmysofaTheSourceBuiltFFmpegTheMissingFilterAndTheSurroundData() throws {
        let notices = try text("THIRD_PARTY_NOTICES.md")
        #expect(notices.contains("libmysofa"))
        #expect(notices.contains("--enable-libmysofa"))
        #expect(notices.contains("scripts/build-ffmpeg.py"))
        #expect(notices.contains("yadif_videotoolbox") && notices.contains("Metal compiler"), "the one filter the build lacks, and why")
        #expect(notices.contains("SADIE II") && notices.contains("University of York") && notices.contains("Apache License, Version 2.0"))
        #expect(notices.contains("modified copy") && notices.contains("not covered by the GNU General Public License"))
        let acknowledgements = try text("ACKNOWLEDGEMENTS.md")
        #expect(acknowledgements.contains("libmysofa") && acknowledgements.contains("SADIE II"))
        // The four notices are reproduced exactly as pinned (the verbatim LICENSE of libmysofa among them).
        let licence = try text("third_party/licenses/libmysofa-1.3.5-LICENSE.txt")
        #expect(licence.contains("Symonics GmbH, Christian Hoene") && notices.contains(licence), "the verbatim libmysofa LICENSE must be in the notices")
        for file in ["speex-resampler", "speex-xiph", "kdtree"] {
            let pinned = try text("third_party/licenses/libmysofa-1.3.5-\(file).txt")
            #expect(notices.contains(pinned), "libmysofa notice \(file) differs from the pinned text")
        }
        // The resource copy that the Help menu opens carries the same.
        let bundled = try #require(FlayerLegalDocuments.bundledURL(for: .thirdPartyNotices))
        #expect(try String(contentsOf: bundled, encoding: .utf8).contains(licence))
    }

    @Test func noticeTablesAreGeneratedFromTheCatalogs() throws {
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-I", Self.root.appendingPathComponent("scripts/generate-third-party-notices.py").path, "--check"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let report = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0, "scripts/generate-third-party-notices.py --check: \(report)")
    }

    @Test func theLicenceIsTheGPLAndNoPublishedTextClaimsOtherwise() throws {
        let license = try text("LICENSE")
        #expect(license.contains("GNU GENERAL PUBLIC LICENSE") && license.contains("Version 3, 29 June 2007"))
        #expect(license.contains("Copyright (C) 2026 Flayer contributors") && license.contains("SPDX-License-Identifier: GPL-3.0-or-later"))
        #expect(!license.contains("MIT License"))
        // The public READMEs are stubs in the full tree and the root files of an export (the folder is not exported).
        let stubs = Self.root.appendingPathComponent("scripts/public-export-stubs").path
        let publicEnglishName = FileManager.default.fileExists(atPath: stubs) ? "scripts/public-export-stubs/README.md" : "README.md"
        let publicChineseName = FileManager.default.fileExists(atPath: stubs) ? "scripts/public-export-stubs/README.zh-CN.md" : "README.zh-CN.md"
        for name in ["LICENSE", "README.md", "THIRD_PARTY_NOTICES.md", "ACKNOWLEDGEMENTS.md", "docs/SOURCES.md", publicEnglishName, publicChineseName] {
            let published = try text(name)
            #expect(!published.contains("derived from the source code of any other media player"), "\(name)")
            #expect(!published.contains("source code is under the [MIT"), "\(name)")
        }
        let sourcesDirectory = Self.root.appendingPathComponent("Sources")
        let enumerator = FileManager.default.enumerator(at: sourcesDirectory, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            guard ["swift", "json"].contains(url.pathExtension) else { continue }
            let content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            #expect(!content.contains("any other media player"), "\(url.lastPathComponent)")
        }
        let readme = try text("README.md")
        #expect(readme.contains("GNU General Public License, version 3 or (at your option) any later") && readme.contains("THIRD_PARTY_NOTICES.md"))
        let publicEnglish = try text(publicEnglishName)
        #expect(publicEnglish.contains("GNU General Public License, version 3 or (at your option) any later") && publicEnglish.contains("THIRD_PARTY_NOTICES.md"))
        let publicChinese = try text(publicChineseName)
        #expect(publicChinese.contains("GNU 通用公共许可证第 3 版或（由您选择的）任何更高版本") && publicChinese.contains("THIRD_PARTY_NOTICES.md"))
        let stub = Self.root.appendingPathComponent("scripts/public-export-stubs/LICENSE")
        if FileManager.default.fileExists(atPath: stub.path) {
            #expect(try String(contentsOf: stub, encoding: .utf8) == license, "the export's LICENSE must equal the tree's")
        }
    }

    /// Third-party author addresses that appear in files kept exactly as their authors wrote them (upstream patch headers,
    /// copyright lines of third-party shaders, a preserved licence text). No other e-mail address may be published; in
    /// particular none of this project's own.
    private nonisolated static let allowedAddresses: [String: Set<String>] = [
        "scripts/mpv-patches/01 Vapoursynth compatibility.patch": ["975235+CrendKing@users.noreply.github.com"],
        "scripts/mpv-patches/02 CoreAudio device UAF.patch": ["random342@airmail.cc"],
        "scripts/mpv-patches/03 ICC BT1886 NaN.patch": ["arch1t3cht@gmail.com"],
        "Sources/Flayer/Resources/MPVShaders/nlmeansLQ.glsl": ["ethanr2048@gmail.com"],
        "Sources/Flayer/Resources/MPVShaders/nlmeansLightLQ.glsl": ["ethanr2048@gmail.com"],
        "third_party/licenses/helper-astring-1.9.0-LICENSE.txt": ["david@bonnet.cc"],
        // libmysofa's kd-tree notice, reproduced exactly as its authors wrote it (it names two author addresses)
        "third_party/licenses/libmysofa-1.3.5-kdtree.txt": ["nuclear@member.fsf.org", "tamas@cs.rhul.ac.uk"],
        "THIRD_PARTY_NOTICES.md": ["nuclear@member.fsf.org", "tamas@cs.rhul.ac.uk"],
        "Sources/Flayer/Resources/Notices/THIRD_PARTY_NOTICES.md": ["nuclear@member.fsf.org", "tamas@cs.rhul.ac.uk"],
    ]
    private nonisolated static let localOnlyPrefixes = ["docs/Flayer/", "docs/module-reports/", "scripts/local/", "scripts/tests/", "scripts/__pycache__/",
                                            "Sources/Flayer/Resources/Language/en.ini", "Sources/Flayer/Resources/Language/zh-Hans.ini",
                                            "docs/FEATURE_MATRIX.md", "docs/PORTING.md", "docs/port_status.json", ".build/", ".git/", "docs/0"]

    private nonisolated static let emailLocalClass = "[A-Za-z0-9._%+\\-]"
    private nonisolated static let emailDomainTail = "[A-Za-z0-9\\-]+(?:\\.[A-Za-z0-9\\-]+)+"
    private nonisolated static let emailPattern = try! NSRegularExpression(pattern: "\(emailLocalClass)+@\(emailDomainTail)")
    private nonisolated static let emailDomainPattern = try! NSRegularExpression(pattern: "^\(emailDomainTail)")

    /// The e-mail addresses a file's text carries, after the exemptions for `user:password@host` in a URL, file names and
    /// placeholders. Same pattern and same matches as running the pattern over the whole text, in linear time: the pattern
    /// starts with a greedy character class, so on a long run of allowed characters (a shader carries a 120,000-character hex
    /// line) it is quadratic. Neither class can match a newline or another "@", so every match consists of the run of local
    /// characters directly before one "@" (not reaching into the previous match) and the run of domain characters directly
    /// after it. The pattern is applied to that window only, and only when the domain half can match at all.
    nonisolated static func emailAddresses(in content: String) -> Set<String> {
        let units = Array(content.utf16)
        func isLocal(_ u: UInt16) -> Bool {
            (u >= 48 && u <= 57) || (u >= 65 && u <= 90) || (u >= 97 && u <= 122) || u == 46 || u == 95 || u == 37 || u == 43 || u == 45
        }
        func isDomain(_ u: UInt16) -> Bool { isLocal(u) && u != 95 && u != 37 && u != 43 }
        var result: Set<String> = []
        var consumed = 0   // end of the previous match: the next one cannot start before it
        for at in units.indices where units[at] == 64 {
            var start = at
            while start > consumed, isLocal(units[start - 1]) { start -= 1 }
            guard start < at else { continue }
            var end = at + 1
            while end < units.count, isDomain(units[end]) { end += 1 }
            let domain = String(decoding: units[(at + 1)..<end], as: UTF16.self)
            guard emailDomainPattern.firstMatch(in: domain, range: NSRange(location: 0, length: domain.utf16.count)) != nil else { continue }
            let window = String(decoding: units[start..<end], as: UTF16.self)
            guard let match = emailPattern.firstMatch(in: window, range: NSRange(location: 0, length: window.utf16.count)) else { continue }
            let address = (window as NSString).substring(with: match.range)
            consumed = start + match.range.location + match.range.length
            if start + match.range.location > 0, units[start + match.range.location - 1] == 58 { continue }  // user:password@host in a URL
            // icon_16x16@2x.png and openssl@4.rb are file names; user@nas.local is a placeholder
            if [".png", ".rb", ".local"].contains(where: { address.hasSuffix($0) }) { continue }
            result.insert(address)
        }
        return result
    }

    /// Addresses in `content` (the text of the file at repository-relative `path`) that are not on the third-party list.
    nonisolated static func unlistedAddresses(in content: String, path: String) -> [String] {
        emailAddresses(in: content).subtracting(allowedAddresses[path] ?? []).sorted()
    }

    /// `async` on purpose: a synchronous test in a main-actor suite runs on the main thread even when it is marked
    /// `nonisolated`, and this scan reads the whole tree (seconds in a loaded run). An asynchronous nonisolated test runs on
    /// the cooperative pool, so the main actor stays free for the tests that need it.
    @Test(.timeLimit(.minutes(1)))
    nonisolated func publishedFilesCarryNoEmailAddressesExceptTheListedThirdPartyOnes() async throws {
        var found: [String: Set<String>] = [:]
        let manager = FileManager.default
        var roots = ["Sources", "scripts", "docs", "third_party"].map { Self.root.appendingPathComponent($0) }
        roots += (try manager.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)).filter { ["md", "json", "txt", "swift"].contains($0.pathExtension) || $0.lastPathComponent == "LICENSE" || $0.lastPathComponent == "Makefile" }
        for start in roots {
            let enumerator = manager.enumerator(at: start, includingPropertiesForKeys: [.isRegularFileKey])
            var files = [start]
            while let url = enumerator?.nextObject() as? URL { files.append(url) }
            for url in files {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let relative = String(url.path.dropFirst(Self.root.path.count + 1))
                if Self.localOnlyPrefixes.contains(where: { relative.hasPrefix($0) }) { continue }
                guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let addresses = Self.emailAddresses(in: content)
                if !addresses.isEmpty { found[relative, default: []].formUnion(addresses) }
            }
        }
        for (path, addresses) in found {
            #expect(addresses.isSubset(of: Self.allowedAddresses[path] ?? []), "\(path) carries an e-mail address that is not on the third-party list: \(addresses.sorted())")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    nonisolated func emailScanFindsAnAddressInsideAVeryLongLine() {
        let run = String(repeating: "ab12", count: 50_000)  // 200,000 allowed characters
        let content = "first line\n" + run + "x@example.org " + run + "\nlast line\n"
        // The greedy local part takes the whole run before "@"; what matters is that the address is found and the scan returns.
        #expect(Self.emailAddresses(in: content) == [run + "x@example.org"])
    }

    @Test nonisolated func emailScanFindsAddressesAtTheVeryStartAndEndOfAFile() {
        #expect(Self.emailAddresses(in: "a@b.example and more\nmiddle\nthe end c@d.example") == ["a@b.example", "c@d.example"])
        #expect(Self.emailAddresses(in: "only@one.example") == ["only@one.example"])
        #expect(Self.emailAddresses(in: "x@y.example\r\nz@w.example\r\n") == ["x@y.example", "z@w.example"])
    }

    @Test(.timeLimit(.minutes(1)))
    nonisolated func aLongLineWithoutAtSignYieldsNothing() {
        let content = String(repeating: "0123456789abcdef", count: 12_500) + "\n" + String(repeating: "a.b-", count: 50_000)
        #expect(Self.emailAddresses(in: content).isEmpty)
    }

    @Test nonisolated func emailScanKeepsItsExemptionsAndTheThirdPartyList() {
        #expect(Self.emailAddresses(in: "postgres://user:secret@db.example.com/x").isEmpty)  // preceded by ":"
        #expect(Self.emailAddresses(in: "icon_16x16@2x.png openssl@4.rb user@nas.local").isEmpty)
        let notice = "Copyright (c) 2010 Someone <ethanr2048@gmail.com>"
        #expect(Self.unlistedAddresses(in: notice, path: "Sources/Flayer/Resources/MPVShaders/nlmeansLQ.glsl").isEmpty)
        #expect(Self.unlistedAddresses(in: notice, path: "Sources/Flayer/Other.swift") == ["ethanr2048@gmail.com"])
        #expect(Self.unlistedAddresses(in: notice + " other@example.org", path: "Sources/Flayer/Resources/MPVShaders/nlmeansLQ.glsl") == ["other@example.org"])
    }

    /// The scan as it was before the linear-time rewrite: the unchanged pattern over the whole string, with the same exemptions.
    private nonisolated static func wholeStringEmailAddresses(in content: String) -> Set<String> {
        let text = content as NSString
        var result: Set<String> = []
        for match in emailPattern.matches(in: content, range: NSRange(location: 0, length: text.length)) {
            if match.range.location > 0, text.character(at: match.range.location - 1) == 58 { continue }
            let address = text.substring(with: match.range)
            if [".png", ".rb", ".local"].contains(where: { address.hasSuffix($0) }) { continue }
            result.insert(address)
        }
        return result
    }

    /// Short strings built from the pattern's classes and their edges: the linear scan must agree with the whole-string
    /// pattern on every one, in particular where a match would have to start inside the previous one.
    @Test nonisolated func theLinearEmailScanAgreesWithTheWholeStringPatternOnTrickyInputs() {
        let cases = [
            "a@b.c@d.e", "a@b.c@d.e@f.g", "a@b.c d@e.f", "a@b.cd@e.fg", "a@b.c-d@e.f", "a@b.c.d@e.f", "a@b.c%d@e.f", "a@b.c_d@e.f", "a@b.c+d@e.f",
            "a@b.cc@dd.ee", "x@y.zz\nw@v.uu", "a@b.c,d@e.f", "a@b.c;d@e.f", "a@b.c<d@e.f>",
            "a@b.c", "a@b.c ", " a@b.c", "\na@b.c\n", "<a@b.c>", "(a@b.c)", "\"a@b.c\"",
            "@", "@@", "@@@", "a@", "@a", "@a.b", "a@@b.c", "a@@b.c@@d.e", "@@a@b.c", "a@b.c@@", "...@b.c", "a@...", "a@.b", "a@b.", "a@b..c", "a@b.c.",
            "..", "a..b@c.d", "a@b..c@d.e", ".a@b.c", "a.@b.c", "-a@b.c", "a-@b.c-", "a@-b.-c", "a@b-.c-", "a@b-c.d-e",
            "x@y.z\r\nw@v.u\r\n", "a@b.c\r", "\r\na@b.c", "a\r@b.c", "a@b\r.c", "a\n@b.c", "a@\nb.c", "a@b\n.c",
            "a:b@c.d", "user:pw@host.example", ":a@b.c", "a@b.c:d@e.f", "a:b@c.d:e@f.g", "::a@b.c", "a@b.c::d@e.f", "://x@y.z",
            "a%b@c.d", "a+b@c.d", "a_b@c.d", "a%+_-.@b.c", "a@b_c.d", "a@b%c.d", "a@b+c.d", "a@b.c_d", "a@b.c%d", "a@b.c+d",
            "icon_16x16@2x.png", "openssl@4.rb", "user@nas.local", "a@b.png", "a@b.png@c.d", "a@b.rb.c", "a@b.local.c", "x@y.png a@b.c",
            "1@2.3", "0@9.0", "Z@A.z", "a@B.C", "é@b.c", "a@é.c", "a@b.é", "日本@b.c", "a@b.c日本", "a日@b.c", "a\u{1F600}@b.c", "a@b.c\u{1F600}d@e.f",
            "a@b.c@d.e@f.g@h.i", "a@a@a.a@a.a", "a.a@a.a@a.a", "ab@cd.ef@gh.ij@kl.mn", "a@b.c a@b.c", "a@b.ca@b.c", "a@b.c.a@b.c",
            "a@b@c.d", "a@b.c@d", "a@b@c", "a@b.c@d@e.f", "a b@c.d", "a\tb@c.d", "a@b.c\td@e.f", "a@b .c", "a@ b.c",
            String(repeating: "a", count: 40) + "@" + String(repeating: "b", count: 40) + ".c",
            String(repeating: "a@b.c", count: 6), String(repeating: "a@b.c ", count: 6), String(repeating: "a.", count: 20) + "@b.c",
            "@" + String(repeating: "a", count: 20) + "@b.c", String(repeating: "@", count: 10) + "a@b.c" + String(repeating: "@", count: 10),
        ]
        for content in cases {
            #expect(Self.emailAddresses(in: content) == Self.wholeStringEmailAddresses(in: content),
                    "differs on \(content.debugDescription): linear \(Self.emailAddresses(in: content).sorted()), whole-string \(Self.wholeStringEmailAddresses(in: content).sorted())")
        }
        #expect(Self.emailAddresses(in: "a@b.c@d.e") == ["a@b.c"], "A match never reaches back into the one before it")
    }

    @Test func theAboutLineCarriesTheCopyrightAndLicence() {
        #expect(AppInfo.copyright == "Copyright © 2026 Flayer contributors. Licensed under the GNU General Public License, version 3 or later.")
        let credits = String(FlayerAboutPanel.noticeText().characters)
        #expect(credits.contains(FlayerLegalDocuments.repositoryURL.absoluteString))
        FlayerL10n.$override.withValue(.en) {
            #expect(String(FlayerAboutPanel.noticeText().characters).contains("no warranty"))
        }
    }

    @Test func mpcHCPortHeadersCiteAnAuthorListThatExistsAtTheirCommit() throws {
        let shaders = Self.root.appendingPathComponent("Sources/Flayer/Resources")
        let fileManager = FileManager.default
        var checked = 0
        for directory in ["MPVShaders", "Shaders"] {
            let folder = shaders.appendingPathComponent(directory)
            for name in try fileManager.contentsOfDirectory(atPath: folder.path) where name.hasSuffix(".glsl") || name.hasSuffix(".metal.txt") {
                let body = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
                // The compatibility pack (full tree only) has its own header format and is not a GPL-3.0-or-later port.
                guard body.contains("mpc-hc/mpc-hc/blob/"), body.contains("SPDX-License-Identifier: GPL-3.0-or-later") else { continue }
                checked += 1
                #expect(!body.contains("see Authors.txt in the MPC-HC repository"), "\(name)")
                if body.contains("blob/da6407dd4522973ce5e6b152b4264d88acac7595/") {
                    #expect(body.contains("src/apps/mplayerc/Authors.txt at the commit above"), "\(name)")
                } else if body.contains("blob/f7c5f5ef244a771d2c796f1db29c6f2826a63084/") {
                    #expect(body.contains("docs/Authors.txt at the commit above"), "\(name)")
                }
            }
        }
        #expect(checked >= 39, "19 Metal ports and 20 GLSL files")
    }
}
